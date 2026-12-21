target "docker-metadata-action" {}

variable "APP" {
  default = "soniox-openai-bridge"
}

# Supplied by the image workflow from mix.exs; no default on purpose.
variable "VERSION" {}

variable "SOURCE" {
  default = "https://github.com/TomGrozev/soniox-openai-bridge"
}

group "default" {
  targets = ["image-local"]
}

target "image" {
  inherits = ["docker-metadata-action"]
  args = {
    VERSION = "${VERSION}"
  }
  labels = {
    "org.opencontainers.image.source" = "${SOURCE}"
  }
}

target "image-local" {
  inherits  = ["image"]
  platforms = ["linux/amd64"]
  output    = ["type=docker"]
  tags      = ["${APP}:${VERSION}"]
}

target "image-all" {
  inherits  = ["image"]
  platforms = [
    "linux/amd64",
    "linux/arm64"
  ]
}
