#!/bin/bash
#
# Terraform's AWS provider in the preview: the settings that let Terraform plan
# with it and no credentials. Sourced by ../preview.sh.

# Prints an override block for each AWS provider block of the unit in DIR,
# aliased blocks included.
terraform_preview_provider_aws() {
  local dir="$1"
  local alias assumes_role
  while read -r assumes_role alias; do
    [[ -z "${alias}" || "${alias}" =~ ${TERRAFORM_PROVIDER_ALIAS_PATTERN} ]] || {
      echo "The preview cannot use the alias '${alias}' of an AWS provider block. Start the alias with a letter or an underscore, and use only letters, digits, underscores and dashes." >&2
      return 1
    }
    echo 'provider "aws" {'
    [[ -z "${alias}" ]] || echo "  alias = \"${alias}\""
    echo '  skip_credentials_validation = true'
    echo '  skip_requesting_account_id  = true'
    echo '  skip_metadata_api_check     = true'
    # An empty assume_role block replaces the block's own, so no role is
    # assumed. It is added only to a block that assumes a role.
    [[ "${assumes_role}" != true ]] || echo '  assume_role {}'
    echo '}'
  done < <(terraform_provider_blocks "${dir}" aws assume_role)
}
