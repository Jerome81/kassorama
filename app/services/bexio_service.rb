require 'net/http'
require 'json'
require 'securerandom'
require 'cgi'

class BexioService
  BEXIO_AUTH_URL = "https://auth.bexio.com/realms/bexio/protocol/openid-connect/auth"
  BEXIO_TOKEN_URL = "https://auth.bexio.com/realms/bexio/protocol/openid-connect/token"
  BEXIO_API_URL = "https://api.bexio.com/2.0"
  BEXIO_API_URL_30 = "https://api.bexio.com/3.0"

  TAX_CODE_MAPPING = {
    "2.6" => "UR26",
    "8.1" => "UN81"
  }.freeze

  ExportResult = Struct.new(:exported_days, :exported_entries, :errors, keyword_init: true) do
    def success?
      errors.empty?
    end
  end

  attr_reader :client_id, :client_secret, :redirect_uri

  def initialize(redirect_uri = nil)
    # Default redirect UI, can be overridden
    @redirect_uri = redirect_uri || "http://localhost:3000/accounting/bexio_callback"
    @client_id = Setting[:bexio_client_id]
    @client_secret = Setting[:bexio_client_secret]
  end

  def configured?
    @client_id.present? && @client_secret.present?
  end

  def authorize_url
    scope = "openid profile offline_access accounting contact_show"
    state = SecureRandom.hex(16)
    "#{BEXIO_AUTH_URL}?client_id=#{@client_id}&redirect_uri=#{CGI.escape(@redirect_uri)}&scope=#{CGI.escape(scope)}&state=#{state}&response_type=code"
  end

  def exchange_token(code)
    uri = URI(BEXIO_TOKEN_URL)
    res = Net::HTTP.post_form(uri, {
      client_id: @client_id,
      client_secret: @client_secret,
      redirect_uri: @redirect_uri,
      code: code,
      grant_type: 'authorization_code'
    })

    handle_token_response(res)
  end

  def refresh_token!
    refresh_token = Setting[:bexio_refresh_token]
    return nil unless refresh_token

    uri = URI(BEXIO_TOKEN_URL)
    res = Net::HTTP.post_form(uri, {
      client_id: @client_id,
      client_secret: @client_secret,
      refresh_token: refresh_token,
      grant_type: 'refresh_token'
    })

    handle_token_response(res)
  end

  def export_pending_entries(date: nil)
    entries = Entry.where(exported_at: nil)
    entries = entries.where(booking_date: date) if date.present?
    entries = entries.order(:booking_date, :id)

    exported_days = 0
    exported_entries = 0
    collected_errors = []

    entries.group_by(&:booking_date).each do |booking_date, daily_entries|
      date_label = booking_date&.strftime("%d.%m.%Y") || "Ohne Datum"
      lines = []

      daily_agg = daily_entries.group_by { |e| [e.debit_account, e.credit_account, e.tax_code] }

      daily_agg.each do |(debit, credit, tax), group|
        sum = group.sum(&:amount)
        lines << {
          description: "Tagesumsatz #{date_label}",
          amount: sum,
          debit_account: debit,
          credit_account: credit,
          tax_code: tax
        }
      end

      begin
        send_manual_entry(booking_date, "Tagesumsatz #{date_label}", lines)
        exported_time = Time.current
        Entry.where(id: daily_entries.map(&:id)).update_all(exported_at: exported_time)

        order_ids = daily_entries.filter_map(&:order_id)
        daily_entries.each do |entry|
          next if entry.order_id.present?
          if (m = entry.reference_number.to_s.match(/\A(\d+)\//))
            order_ids << m[1].to_i
          end
        end
        order_ids.uniq!
        Order.where(id: order_ids, exported: nil).update_all(exported: exported_time) if order_ids.any?

        transaction_ids = daily_entries.filter_map(&:transaction_id).uniq
        Transaction.where(id: transaction_ids, exported: nil).update_all(exported: exported_time) if transaction_ids.any?

        exported_days += 1
        exported_entries += daily_entries.size
      rescue => e
        error_msg = "#{date_label}: #{e.message}"
        Rails.logger.error "Bexio Export Error: #{error_msg}"
        collected_errors << error_msg
      end
    end

    ExportResult.new(
      exported_days: exported_days,
      exported_entries: exported_entries,
      errors: collected_errors
    )
  end

  def send_manual_entry(date, description, lines)
    ensure_valid_token!

    url = "#{BEXIO_API_URL_30}/accounting/manual_entries"

    # Resolve and validate all lines before posting to avoid partial exports on lookup errors
    prepared_entries = lines.map do |line|
      debit_id = find_account_id_by_number(line[:debit_account])
      credit_id = find_account_id_by_number(line[:credit_account])

      unless debit_id && credit_id
        raise "Bexio-Konto-ID für #{line[:debit_account]} oder #{line[:credit_account]} konnte nicht gefunden werden"
      end

      tax_id = nil
      tax_account_id = nil
      bexio_tax_code = resolve_bexio_tax_code_name(line[:tax_code])

      if bexio_tax_code.present?
        tax_id = find_tax_id_by_code(bexio_tax_code)
        unless tax_id
          raise "Bexio-Steuercode '#{bexio_tax_code}' konnte nicht gefunden werden"
        end
        tax_account_id = credit_id
      end

      {
        description: line[:description],
        amount: line[:amount].to_f.round(2),
        debit_account_id: debit_id,
        credit_account_id: credit_id,
        tax_id: tax_id,
        tax_account_id: tax_account_id,
        currency_id: 1,
        currency_factor: 1
      }
    end

    prepared_entries.map do |entry_line|
      reference_nr = fetch_next_ref_nr
      payload = {
        type: "manual_single_entry",
        date: date.to_s,
        reference_nr: reference_nr,
        entries: [entry_line]
      }

      response = request(:post, url, payload)

      if response.code.to_i >= 200 && response.code.to_i < 300
        JSON.parse(response.body)
      else
        raise "Bexio-API-Fehler: #{response.body}"
      end
    end
  end

  def fetch_accounts
    # GET /2.0/accounts (General Ledger Accounts)
    url = "#{BEXIO_API_URL}/accounts"
    response = request(:get, url)
    
    if response.code.to_i == 200
        JSON.parse(response.body)
    else
        raise "Bexio-Konten konnten nicht geladen werden: #{response.code} - #{response.body}"
    end
  end

  def fetch_taxes
    # GET /3.0/taxes
    url = "#{BEXIO_API_URL_30}/taxes"
    response = request(:get, url)
    
    if response.code.to_i == 200
      JSON.parse(response.body)
    else
      raise "Bexio-Steuercodes konnten nicht geladen werden: #{response.code} - #{response.body}"
    end
  end

  def fetch_next_ref_nr
    # GET /3.0/accounting/manual_entries/next_ref_nr
    url = "#{BEXIO_API_URL_30}/accounting/manual_entries/next_ref_nr"
    response = request(:get, url)

    if response.code.to_i == 200
      data = JSON.parse(response.body)
      next_ref_nr = data['next_ref_nr']
      raise "Bexio-Belegnummer konnte nicht gelesen werden: #{response.body}" if next_ref_nr.blank?

      next_ref_nr
    else
      raise "Nächste Bexio-Belegnummer konnte nicht geladen werden: #{response.code} - #{response.body}"
    end
  end

  private

  def handle_token_response(res)
    data = JSON.parse(res.body)
    if data['access_token']
      Setting[:bexio_access_token] = data['access_token']
      Setting[:bexio_refresh_token] = data['refresh_token']
      # Setting[:bexio_expires_at] = Time.now + data['expires_in'].to_i # Optional
      true
    else
      false
    end
  end

  def ensure_valid_token!
    # Basic check - if we get 401 later we retry, but here we can check expiration if we stored it.
    # For now, just rely on try/catch logic or explicit refresh if needed.
    # Ideally, we check simplistic validity or just refresh if missing.
    unless Setting[:bexio_access_token]
        raise "Kein Zugriffstoken vorhanden. Bitte authentifizieren Sie sich zuerst."
    end
  end

  def request(method, url, payload = nil)
    uri = URI(url)
    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl = true
    
    req = nil
    if method == :post
        req = Net::HTTP::Post.new(uri.request_uri)
        req.body = payload.to_json if payload
    else
        req = Net::HTTP::Get.new(uri.request_uri)
    end
    
    req['Authorization'] = "Bearer #{Setting[:bexio_access_token]}"
    req['Accept'] = 'application/json'
    req['Content-Type'] = 'application/json'
    
    res = http.request(req)
    
    # Auto-refresh token on 401
    if res.code == '401'
        if refresh_token!
            # Retry once
            req['Authorization'] = "Bearer #{Setting[:bexio_access_token]}"
            res = http.request(req)
        end
    end
    
    res
  end

  # Helper: We likely need to cache this map to avoid N+1 API calls
  def find_account_id_by_number(number)
    # 1. Try DB lookup (BexioAccount)
    if account = BexioAccount.find_by(account_number: number.to_s)
        return account.bexio_id.to_i
    end
    
    # 2. Fallback to API map if not in DB (Optional, but safe)
    # Memoize in instance for the duration of the request
    @accounts_map ||= fetch_accounts_map
    @accounts_map[number.to_s]
  end

  def fetch_accounts_map
    accounts = fetch_accounts
    # Map: "1000" => 15 (id)
    map = {}
    accounts.each do |acc|
        manual_account_number = acc['account_no'] # Field might differ, usually 'account_no' or 'number'
        # In docs: "account_no"
        map[manual_account_number.to_s] = acc['id']
    end
    map
  end

  def resolve_bexio_tax_code_name(raw_tax_code)
    code = raw_tax_code.to_s.strip
    return nil if code.blank?

    normalized_numeric = code.delete("%").tr(",", ".").strip
    if normalized_numeric.match?(/\A\d+(?:\.\d+)?\z/)
      float_val = normalized_numeric.to_f
      return nil if float_val.zero?

      key = format("%.1f", float_val)
      return TAX_CODE_MAPPING[key] || TAX_CODE_MAPPING[normalized_numeric] || code
    end

    code
  end

  def find_tax_id_by_code(code)
    if tax_obj = BexioTaxCode.find_by(name: code.to_s)
      return tax_obj.bexio_id.to_i
    end

    @taxes_map ||= fetch_taxes_map
    @taxes_map[code.to_s]
  end

  def fetch_taxes_map
    taxes = fetch_taxes
    map = {}
    taxes.each do |tax|
      next unless tax['id'] && tax['code']
      next if tax['is_active'] == false

      map[tax['code'].to_s] = tax['id'].to_i
    end
    map
  end
end
