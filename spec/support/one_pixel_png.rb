# Smallest valid PNG (1x1 transparent pixel), for attachments that are
# validated as real images, where dummy bytes won't attach. Defined once: a
# constant assigned inside a describe block is global all the same, and two
# spec files each assigning it meant the later-loaded one replaced the other's.
ONE_PIXEL_PNG = Base64.decode64(
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
).freeze
