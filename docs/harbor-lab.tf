terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = "ap-south-1"
}

variable "key_name" {
  description = "Existing EC2 key pair in Mumbai"
  type        = string
}
variable "client_cidr" {
  description = "Trusted test network IPv4 CIDR, for example your public IP with /32"
  type        = string
}
variable "ssh_ip" {
  description = "Administrator public IPv4 address without /32"
  type        = string
}

data "aws_vpc" "default" {
  default = true
}
data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
  filter {
    name   = "default-for-az"
    values = ["true"]
  }
}
data "aws_ssm_parameter" "ubuntu" {
  name = "/aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id"
}
resource "aws_security_group" "lab" {
  name_prefix = "harbor-lab-"
  vpc_id      = data.aws_vpc.default.id
  dynamic "ingress" {
    for_each = { "22" = ["${var.ssh_ip}/32"], "80" = ["0.0.0.0/0"], "443" = distinct([var.client_cidr, "${var.ssh_ip}/32"]) }
    content {
      protocol    = "tcp"
      from_port   = tonumber(ingress.key)
      to_port     = tonumber(ingress.key)
      cidr_blocks = ingress.value
    }
  }
  egress {
    protocol    = "-1"
    from_port   = 0
    to_port     = 0
    cidr_blocks = ["0.0.0.0/0"]
  }
}
resource "aws_instance" "lab" {
  ami                         = nonsensitive(data.aws_ssm_parameter.ubuntu.value)
  instance_type               = "t3.large"
  subnet_id                   = sort(data.aws_subnets.default.ids)[0]
  key_name                    = var.key_name
  associate_public_ip_address = true
  vpc_security_group_ids      = [aws_security_group.lab.id]
  metadata_options {
    http_tokens = "required"
  }
  root_block_device {
    volume_size = 40
    volume_type = "gp3"
    encrypted   = true
  }
  tags = { Name = "harbor-lab" }
}
resource "aws_s3_bucket" "lab" {
  bucket_prefix = "harbor-lab-"
  force_destroy = false
}
resource "aws_s3_bucket_public_access_block" "lab" {
  bucket                  = aws_s3_bucket.lab.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}
resource "aws_s3_bucket_server_side_encryption_configuration" "lab" {
  bucket = aws_s3_bucket.lab.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}
resource "aws_s3_bucket_lifecycle_configuration" "lab" {
  bucket = aws_s3_bucket.lab.id
  rule {
    id     = "abort-incomplete"
    status = "Enabled"
    filter {}
    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
}
resource "aws_iam_policy" "lab" {
  name_prefix = "harbor-lab-"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:GetBucketLocation", "s3:ListBucket", "s3:ListBucketMultipartUploads"]
        Resource = aws_s3_bucket.lab.arn
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:ListMultipartUploadParts", "s3:AbortMultipartUpload"]
        Resource = "${aws_s3_bucket.lab.arn}/*"
      }
    ]
  })
}
output "public_ip" { value = aws_instance.lab.public_ip }
output "bucket" { value = aws_s3_bucket.lab.id }
output "policy_arn" { value = aws_iam_policy.lab.arn }
