module ApplicationHelper
  def article_thumbnail_tag(record, size: :md, show_placeholder: true)
    dimensions = size == :sm ? "w-9 h-9" : "w-12 h-12"
    img_classes = "#{dimensions} rounded-md object-cover border border-gray-200 bg-gray-100 shrink-0"

    if record.respond_to?(:image) && record.image.attached?
      image_tag(record.image, alt: record.name, loading: "lazy", class: img_classes)
    elsif record.respond_to?(:picture) && record.picture.present?
      tag.img(src: record.picture, alt: record.name, loading: "lazy", class: img_classes)
    elsif show_placeholder
      icon_classes = size == :sm ? "w-4 h-4" : "w-5 h-5"
      tag.div(class: "#{dimensions} rounded-md border border-gray-200 bg-gray-100 flex items-center justify-center text-gray-300 shrink-0") do
        tag.svg(class: icon_classes, fill: "none", stroke: "currentColor", viewBox: "0 0 24 24", "aria-hidden": true) do
          tag.path("stroke-linecap": "round", "stroke-linejoin": "round", "stroke-width": "2", d: "M4 16l4.586-4.586a2 2 0 012.828 0L16 16m-2-2l1.586-1.586a2 2 0 012.828 0L20 14m-6-6h.01M6 20h12a2 2 0 002-2V6a2 2 0 00-2-2H6a2 2 0 00-2 2v12a2 2 0 002 2z")
        end
      end
    end
  end
end
