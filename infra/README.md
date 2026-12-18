# infra

The AWS side of https://packages.ufosoft.app, all in `main.tf`:

- the host bucket, private behind CloudFront, with its ACM certificate and A/AAAA records. Its
  policy refuses a write without `If-None-Match` outside the keys, indexes and feeds
  (`mutable_paths`), so a published file cannot be replaced;
- the staging bucket that app releases upload to, which drops files after 30 days;
- the bucket that holds reprepro's database (`db/`) and each app's newest version
  (`versions/<app>`) between runs;
- the Secrets Manager secret for the GPG signing key;
- the roles of the publish workflow's check and publish jobs;
- one upload role per app (`upload_apps`), which the app's release workflow assumes on its release
  tags to write to its own folder in staging.

The stack lives in the same AWS account as ufosoft-website and looks up two things owned by other
stacks: the `ufosoft.app` hosted zone (starman-source's Terraform) and the GitHub OIDC provider (the
website's stack). State sits in the website's state bucket under `packages/terraform.tfstate`.

## Applying

By hand, with administrator credentials for that account, since the stack reads and creates IAM
resources. CI never applies.

```sh
cd infra
terraform init
terraform plan
terraform apply
```

The first apply waits for the certificate to be issued, which takes a few minutes. Commit
`.terraform.lock.hcl` when `init` changes it.

The publish workflow reads the outputs as repository variables:

```sh
gh variable set HOST_BUCKET --body "$(terraform output -raw host_bucket)"
gh variable set STAGING_BUCKET --body "$(terraform output -raw staging_bucket)"
gh variable set REPREPRO_BUCKET --body "$(terraform output -raw reprepro_bucket)"
gh variable set DISTRIBUTION_ID --body "$(terraform output -raw distribution_id)"
gh variable set SIGNING_KEY_SECRET --body "$(terraform output -raw signing_key_secret)"
gh variable set CHECK_ROLE_ARN --body "$(terraform output -raw check_role_arn)"
gh variable set PUBLISH_ROLE_ARN --body "$(terraform output -raw publish_role_arn)"
```

An app's release workflow reads its role and the staging bucket as variables of its own repository.
For the Starman desktop app:

```sh
gh variable set PACKAGES_UPLOAD_ROLE_ARN -R ufo-soft/starman-source \
  --body "$(terraform output -json upload_role_arns | jq -r '."starman-desktop"')"
gh variable set PACKAGES_STAGING_BUCKET -R ufo-soft/starman-source \
  --body "$(terraform output -raw staging_bucket)"
```

## The publish environment

Set this up on GitHub before `publish.yml` merges and before the key is stored. GitHub creates a
missing environment without any protection the first time a job names it. The environment is called
`publish`, with:

- deployment branches limited to `main`;
- the organization owners as required reviewers, with self-review allowed;
- administrators not allowed to bypass the rules.

## The signing key

Terraform creates the secret empty and never holds the key. The key is generated and stored by
hand, after the stack is applied and the `publish` environment is set up.
