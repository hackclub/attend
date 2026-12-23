Rails.application.config.to_prepare do
  ActiveStorage::SetBlob.prepend(PrivateFileLinks)
end
