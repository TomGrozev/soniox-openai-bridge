variable "APP" {
  default = "soniox-openai-bridge"
}

variable "IMAGE" {
  default = "ghcr.io/tomgrozev/soniox-openai-bridge"
}

# Safe default so `image-all` never produces an untagged image; the workflow
# overrides this with the immutable `sha-<short>` candidate tag on publish.
variable "TAG" {
  default = "dev"
}

# Safe default so a bare `docker buildx bake` still produces a valid tag
# (never `soniox-openai-bridge:`); the workflow overrides this from mix.exs.
variable "VERSION" {
  default = "dev"
}

variable "SOURCE" {
  default = "https://github.com/TomGrozev/soniox-openai-bridge"
}

group "default" {
  targets = ["image-local"]
}

target "image" {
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
  inherits = ["image"]
  platforms = [
    "linux/amd64",
    "linux/arm64"
  ]
  tags = ["${IMAGE}:${TAG}"]
}
