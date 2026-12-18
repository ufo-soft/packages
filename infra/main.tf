# packages.ufosoft.app: the host bucket behind CloudFront, the staging and reprepro buckets, the
# signing key's secret, and the roles of the publish workflow's check and publish jobs. Applied by
# hand. Adapted from caelus/infra.

terraform {
  required_version = ">= 1.10"

  # The website's state bucket, under this stack's own key. use_lockfile holds the lock in S3.
  backend "s3" {
    bucket       = "ufosoft-web-tfstate"
    key          = "packages/terraform.tfstate"
    region       = "us-east-1"
    use_lockfile = true
  }

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

# One region: CloudFront reads its certificate from us-east-1, and the buckets sit beside it.
provider "aws" {
  region = "us-east-1"

  default_tags {
    tags = {
      Project   = "ufosoft-packages"
      ManagedBy = "terraform"
    }
  }
}

data "aws_caller_identity" "current" {}

locals {
  domain = "packages.ufosoft.app"
  zone   = "ufosoft.app"

  # Bucket names are global, so these carry the account ID.
  buckets = {
    host     = "ufosoft-packages-${data.aws_caller_identity.current.account_id}"
    staging  = "ufosoft-packages-staging-${data.aws_caller_identity.current.account_id}"
    reprepro = "ufosoft-packages-reprepro-${data.aws_caller_identity.current.account_id}"
  }

  # GitHub issues ID-augmented OIDC claims: the subject names the owner and repository with their
  # IDs (gh api repos/ufo-soft/packages). Its docs do not say whether job_workflow_ref does too, so
  # both exact forms are listed. A wildcard would also match other owners' repositories.
  oidc_repository = "ufo-soft@174381133/packages@1501086101"
  oidc_workflows = [
    for repository in ["ufo-soft/packages", local.oidc_repository] :
    "${repository}/.github/workflows/publish.yml@refs/heads/main"
  ]

  # Host paths that a publish run overwrites: the keys, the indexes and the update feeds.
  mutable_paths = [
    "ufosoft.asc",
    "ufosoft.gpg",
    "apt/dists/*",
    "rpm/repodata/*",
    "rpm/ufosoft.repo",
    "downloads/*/latest*.yml",
  ]
}

# ---- Buckets ----
# All private. CloudFront reads the host bucket; the roles below reach the rest.

resource "aws_s3_bucket" "this" {
  for_each = local.buckets
  bucket   = each.value
}

resource "aws_s3_bucket_public_access_block" "this" {
  for_each                = aws_s3_bucket.this
  bucket                  = each.value.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "this" {
  for_each = aws_s3_bucket.this
  bucket   = each.value.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# The publish role cannot delete, but it can overwrite. Versioning keeps the overwritten copy.
resource "aws_s3_bucket_versioning" "this" {
  for_each = toset(["host", "reprepro"])
  bucket   = aws_s3_bucket.this[each.key].id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "versioned" {
  for_each = aws_s3_bucket_versioning.this
  bucket   = each.value.bucket

  rule {
    id     = "expire-noncurrent"
    status = "Enabled"
    filter {}

    noncurrent_version_expiration {
      noncurrent_days = 90
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "staging" {
  bucket = aws_s3_bucket.this["staging"].id

  rule {
    id     = "expire"
    status = "Enabled"
    filter {}

    expiration {
      days = 30
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
}

# ListBucket makes S3 answer a missing key with 404 instead of 403. It also lets a request for the
# bucket itself list it: the distribution's default root object turns / into /index.html, and the
# cache policy forwards no query string, so no request through CloudFront reaches S3 as a listing.
data "aws_iam_policy_document" "host" {
  statement {
    actions   = ["s3:GetObject", "s3:ListBucket"]
    resources = [aws_s3_bucket.this["host"].arn, "${aws_s3_bucket.this["host"].arn}/*"]

    principals {
      type        = "Service"
      identifiers = ["cloudfront.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "AWS:SourceArn"
      values   = [aws_cloudfront_distribution.host.arn]
    }
  }

  # A published file is never replaced: every write outside the indexes, feeds and keys must carry
  # If-None-Match, which fails if the key exists. A new path is covered until it is listed here.
  statement {
    sid           = "RefuseReplacingPublishedFiles"
    effect        = "Deny"
    actions       = ["s3:PutObject"]
    not_resources = [for path in local.mutable_paths : "${aws_s3_bucket.this["host"].arn}/${path}"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "Null"
      variable = "s3:if-none-match"
      values   = ["true"]
    }

    # True for PutObject and CompleteMultipartUpload, which create the object. The other multipart
    # calls take no conditional header.
    condition {
      test     = "Bool"
      variable = "s3:ObjectCreationOperation"
      values   = ["true"]
    }
  }
}

resource "aws_s3_bucket_policy" "host" {
  bucket = aws_s3_bucket.this["host"].id
  policy = data.aws_iam_policy_document.host.json
}

# ---- Certificate ----
# ACM resolves the validation records itself; the distribution waits for issuance.

resource "aws_acm_certificate" "host" {
  domain_name       = local.domain
  validation_method = "DNS"

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_route53_record" "acm_validation" {
  for_each = {
    for option in aws_acm_certificate.host.domain_validation_options : option.domain_name => option
  }

  zone_id = data.aws_route53_zone.app.zone_id
  name    = each.value.resource_record_name
  type    = each.value.resource_record_type
  ttl     = 60
  records = [each.value.resource_record_value]
}

resource "aws_acm_certificate_validation" "host" {
  certificate_arn         = aws_acm_certificate.host.arn
  validation_record_fqdns = [for record in aws_route53_record.acm_validation : record.fqdn]
}

# ---- Distribution ----

# Honors each object's Cache-Control. Its 1-second minimum TTL holds a no-cache index at the edge
# for at most a second. UseOriginCacheControlHeaders would put Host and cookies in the cache key,
# which an S3 origin does not support.
data "aws_cloudfront_cache_policy" "optimized" {
  name = "Managed-CachingOptimized"
}

data "aws_cloudfront_response_headers_policy" "security" {
  name = "Managed-SecurityHeadersPolicy"
}

resource "aws_cloudfront_origin_access_control" "host" {
  name                              = local.buckets["host"]
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}

# No custom error responses: apt, dnf and the update client act on S3's own status codes.
resource "aws_cloudfront_distribution" "host" {
  enabled             = true
  is_ipv6_enabled     = true
  comment             = local.domain
  default_root_object = "index.html"
  aliases             = [local.domain]
  price_class         = "PriceClass_100"

  origin {
    origin_id                = "s3-host"
    domain_name              = aws_s3_bucket.this["host"].bucket_regional_domain_name
    origin_access_control_id = aws_cloudfront_origin_access_control.host.id
  }

  default_cache_behavior {
    target_origin_id           = "s3-host"
    viewer_protocol_policy     = "redirect-to-https"
    allowed_methods            = ["GET", "HEAD"]
    cached_methods             = ["GET", "HEAD"]
    compress                   = true
    cache_policy_id            = data.aws_cloudfront_cache_policy.optimized.id
    response_headers_policy_id = data.aws_cloudfront_response_headers_policy.security.id
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    acm_certificate_arn      = aws_acm_certificate_validation.host.certificate_arn
    ssl_support_method       = "sni-only"
    minimum_protocol_version = "TLSv1.2_2021"
  }
}

# ---- DNS ----
# The ufosoft.app zone belongs to starman-source's Terraform; this stack only adds its records.

data "aws_route53_zone" "app" {
  name = local.zone
}

resource "aws_route53_record" "host" {
  for_each = toset(["A", "AAAA"])

  zone_id = data.aws_route53_zone.app.zone_id
  name    = local.domain
  type    = each.key

  alias {
    name                   = aws_cloudfront_distribution.host.domain_name
    zone_id                = aws_cloudfront_distribution.host.hosted_zone_id
    evaluate_target_health = false
  }
}

# ---- Signing key ----
# The value is stored by hand, so it never enters Terraform state.

resource "aws_secretsmanager_secret" "signing_key" {
  name        = "ufosoft-packages-signing-key"
  description = "GPG private key that signs UFO Soft's Linux packages and repository indexes."
}

# ---- Roles ----
# The check and publish roles are assumed only by publish.yml on main in this repository. The
# account has one GitHub OIDC provider, created by the website's stack, so this looks it up rather
# than creating another.

data "aws_iam_openid_connect_provider" "github" {
  url = "https://token.actions.githubusercontent.com"
}

data "aws_iam_policy_document" "assume" {
  for_each = {
    check   = "ref:refs/heads/main"
    publish = "environment:publish"
  }

  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [data.aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${local.oidc_repository}:${each.value}"]
    }

    # The branch that started the run. The environment subject carries no ref, and job_workflow_ref
    # names only the file the job is defined in, which a run from another branch could call.
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:ref"
      values   = ["refs/heads/main"]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:job_workflow_ref"
      values   = local.oidc_workflows
    }
  }
}

resource "aws_iam_role" "check" {
  name               = "ufosoft-packages-check"
  description        = "Assumed by the publish workflow's check job to read staged files."
  assume_role_policy = data.aws_iam_policy_document.assume["check"].json
}

data "aws_iam_policy_document" "check" {
  statement {
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.this["staging"].arn]
  }

  statement {
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.this["staging"].arn}/*"]
  }
}

resource "aws_iam_role_policy" "check" {
  name   = "ufosoft-packages-check"
  role   = aws_iam_role.check.id
  policy = data.aws_iam_policy_document.check.json
}

resource "aws_iam_role" "publish" {
  name               = "ufosoft-packages-publish"
  description        = "Assumed by the publish workflow's publish job to sign and publish packages."
  assume_role_policy = data.aws_iam_policy_document.assume["publish"].json
}

data "aws_iam_policy_document" "publish" {
  statement {
    actions   = ["s3:ListBucket"]
    resources = [for name in ["staging", "host", "reprepro"] : aws_s3_bucket.this[name].arn]
  }

  statement {
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.this["staging"].arn}/*"]
  }

  statement {
    actions   = ["s3:GetObject", "s3:PutObject"]
    resources = [for name in ["host", "reprepro"] : "${aws_s3_bucket.this[name].arn}/*"]
  }

  statement {
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [aws_secretsmanager_secret.signing_key.arn]
  }

  statement {
    actions   = ["cloudfront:CreateInvalidation"]
    resources = [aws_cloudfront_distribution.host.arn]
  }
}

resource "aws_iam_role_policy" "publish" {
  name   = "ufosoft-packages-publish"
  role   = aws_iam_role.publish.id
  policy = data.aws_iam_policy_document.publish.json
}

# ---- Upload roles ----
# One per app, assumed by the app's release workflow on its release tags. It writes only to the
# app's folder in staging. The publish run's approver checks what lands there.
locals {
  # repository is the subject prefix GitHub reports for it, after "repo:" (gh api
  # repos/<owner>/<repo>/actions/oidc/customization/sub). A repository created or renamed after
  # 2026-07-15 has the form owner@id/repo@id, as this one does (oidc_repository).
  upload_apps = {
    starman-desktop = {
      repository    = "ufo-soft/starman-source"
      repository_id = "1270509157"
      workflow      = "release-desktop.yml"
      tags          = "desktop-v*"
    }
  }
}

data "aws_iam_policy_document" "assume_upload" {
  for_each = local.upload_apps

  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [data.aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringLike"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${each.value.repository}:ref:refs/tags/${each.value.tags}"]
    }

    # sub matches by name, which a deleted and recreated repository reuses; the id does not.
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:repository_id"
      values   = [each.value.repository_id]
    }

    condition {
      test     = "StringLike"
      variable = "token.actions.githubusercontent.com:job_workflow_ref"
      values   = ["${each.value.repository}/.github/workflows/${each.value.workflow}@refs/tags/${each.value.tags}"]
    }
  }
}

resource "aws_iam_role" "upload" {
  for_each = local.upload_apps

  name               = "ufosoft-packages-upload-${each.key}"
  description        = "Assumed by ${each.key}'s release workflow to stage its files."
  assume_role_policy = data.aws_iam_policy_document.assume_upload[each.key].json
}

data "aws_iam_policy_document" "upload" {
  for_each = local.upload_apps

  statement {
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.this["staging"].arn}/${each.key}/*"]
  }
}

resource "aws_iam_role_policy" "upload" {
  for_each = local.upload_apps

  name   = "ufosoft-packages-upload-${each.key}"
  role   = aws_iam_role.upload[each.key].id
  policy = data.aws_iam_policy_document.upload[each.key].json
}

# ---- Outputs ----
# The publish workflow reads these as repository variables, except upload_role_arns, which each
# app's repository reads, and url.

output "host_bucket" {
  value = aws_s3_bucket.this["host"].id
}

output "staging_bucket" {
  value = aws_s3_bucket.this["staging"].id
}

output "reprepro_bucket" {
  value = aws_s3_bucket.this["reprepro"].id
}

output "distribution_id" {
  value = aws_cloudfront_distribution.host.id
}

output "signing_key_secret" {
  value = aws_secretsmanager_secret.signing_key.name
}

output "check_role_arn" {
  value = aws_iam_role.check.arn
}

output "publish_role_arn" {
  value = aws_iam_role.publish.arn
}

output "upload_role_arns" {
  value = { for app, role in aws_iam_role.upload : app => role.arn }
}

output "url" {
  value = "https://${local.domain}/"
}
