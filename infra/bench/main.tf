# Launch templates and the box image for the tls-bench fleet.
# A person applies this stack after infra/iam. The harness reads no state.

terraform {
  required_version = ">= 1.12"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.66"
    }
  }
}

variable "account_id" {
  description = "The AWS account ID. Set TF_VAR_account_id in the local environment."
  type        = string

  validation {
    condition     = can(regex("^[0-9]{12}$", var.account_id))
    error_message = "account_id must be 12 digits."
  }
}

locals {
  project = "tls-bench"
  region  = "us-west-2"
}

provider "aws" {
  region              = local.region
  allowed_account_ids = [var.account_id]

  default_tags {
    tags = {
      Project   = local.project
      ManagedBy = "tofu"
    }
  }
}

data "aws_vpc" "bench" {
  filter {
    name   = "tag:Name"
    values = ["baskingspot-bench"]
  }
}

data "aws_subnets" "bench" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.bench.id]
  }

  filter {
    name   = "tag:Name"
    values = ["baskingspot-bench-public"]
  }
}

data "aws_subnet" "bench" {
  for_each = toset(data.aws_subnets.bench.ids)
  id       = each.value
}

locals {
  bench_subnets = { for id, subnet in data.aws_subnet.bench : subnet.availability_zone => id }
}

module "bench" {
  source = "git::https://github.com/baskingspot/infra//modules/bench-base?ref=4aa6e4c9e8cebd4aa15b5fb3b61522052b11db52"

  project    = local.project
  vpc_id     = data.aws_vpc.bench.id
  subnet_ids = local.bench_subnets

  # Official NixOS 25.11.12484.b6018f87da91 AMIs in us-west-2.
  amis = {
    x86_64 = "ami-0e78db03e0a4e1eb0"
    arm64  = "ami-0b1109b091092c6fe"
  }

  image_version = "1"
  nixos_module  = file("${path.module}/image.nix")

  # The bench-iam module names the profile <project>-box.
  instance_profile_name = "${local.project}-box"
}
