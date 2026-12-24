# Random suffix so the bucket name never contains the account ID (spec 3.4).
resource "random_id" "suffix" {
  byte_length = 4

  lifecycle {
    precondition {
      condition     = contains(keys(local.prefixes), terraform.workspace)
      error_message = "Use workspace \"sandbox\" or \"prod\" (tofu workspace new sandbox); the default workspace is not allowed."
    }
  }
}

resource "aws_s3_bucket" "cache" {
  bucket = "${local.prefix}cache-${random_id.suffix.hex}"
}

resource "aws_s3_bucket_public_access_block" "cache" {
  bucket                  = aws_s3_bucket.cache.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "cache" {
  bucket = aws_s3_bucket.cache.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "cache" {
  bucket = aws_s3_bucket.cache.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# Versioning is off (never enabled): nothing to configure.

# The only bucket policy: deny anything that is not TLS. Principal "*" inside a
# Deny is safe; there is no Allow statement.
data "aws_iam_policy_document" "cache_tls_only" {
  statement {
    sid     = "DenyInsecureTransport"
    effect  = "Deny"
    actions = ["s3:*"]
    resources = [
      aws_s3_bucket.cache.arn,
      "${aws_s3_bucket.cache.arn}/*",
    ]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "cache" {
  bucket = aws_s3_bucket.cache.id
  policy = data.aws_iam_policy_document.cache_tls_only.json

  # The public access block must exist first so the policy is checked against it.
  depends_on = [aws_s3_bucket_public_access_block.cache]
}

# Expire logs and manifests only, by prefix filter (never an empty filter, which
# would cover sstate/). sstate/, downloads/ and hashserv/ have no expiry. The
# pruner (M7) removes old objects under sstate/ only (D41); nothing removes
# anything from downloads/ or hashserv/ automatically.
resource "aws_s3_bucket_lifecycle_configuration" "cache" {
  bucket = aws_s3_bucket.cache.id

  rule {
    id     = "expire-logs"
    status = "Enabled"

    filter {
      prefix = "logs/"
    }

    expiration {
      days = 30
    }
  }

  rule {
    id     = "expire-manifests"
    status = "Enabled"

    filter {
      prefix = "manifests/"
    }

    expiration {
      days = 180
    }
  }

  # Bucket-wide, but it only removes unfinished multipart uploads.
  rule {
    id     = "abort-incomplete-multipart"
    status = "Enabled"

    filter {
      prefix = ""
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
}
