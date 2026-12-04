data "terraform_remote_state" "infrastructure" {
  backend = "s3"
  config = {
    bucket  = var.state_bucket
    key     = var.remote_state_key
    region  = var.region
    profile = var.profile
  }
}

locals {
  # Cognito OIDC issuer for the user pool (used for in-app token verification).
  user_cognito_issuer = "https://cognito-idp.${var.region}.amazonaws.com/${data.terraform_remote_state.infrastructure.outputs.user_cognito.user_pool_id}"
}

module "lambda_auth" {
  source = "../modules/lambda-auth"

  product                                = var.product
  org                                    = var.org
  env                                    = var.env
  identifier                             = "lambda_auth"
  region                                 = var.region
  db_proxy_endpoint                      = data.terraform_remote_state.infrastructure.outputs.db.db_proxy_endpoint
  db_secret_arn                          = data.terraform_remote_state.infrastructure.outputs.db.db_secret_arn
  lambda_handler                         = "oqtopus_cloud.lambda_auth.lambda_function.lambda_handler"
  lambda_security_group_ids              = data.terraform_remote_state.infrastructure.outputs.security_group.lambda_security_group_ids
  lambda_subnet_ids                      = data.terraform_remote_state.infrastructure.outputs.network.private_subnet_ids
  client_cognito_user_pool_arn           = data.terraform_remote_state.infrastructure.outputs.user_cognito.user_pool_arn
  client_cognito_user_pool_id            = data.terraform_remote_state.infrastructure.outputs.user_cognito.user_pool_id
  client_cognito_user_pool_web_client_id = data.terraform_remote_state.infrastructure.outputs.user_cognito.user_pool_web_client_id
  power_tools_metrics_namespace          = "lambda_auth"
  power_tools_service_name               = "lambda_auth"
  allow_origins                          = "*"
  allow_credentials                      = "true"
  allow_methods                          = "*"
  allow_headers                          = "*"
  log_level                              = "INFO"
  lambda_timeout                         = 15
  otel_enabled                           = var.otel_enabled
  lambda_log_retention_days              = var.lambda_log_retention_days
}

module "user_api" {
  source = "../modules/api-server"

  product                   = var.product
  org                       = var.org
  env                       = var.env
  identifier                = "user"
  region                    = var.region
  db_proxy_endpoint         = data.terraform_remote_state.infrastructure.outputs.db.db_proxy_endpoint
  db_secret_arn             = data.terraform_remote_state.infrastructure.outputs.db.db_secret_arn
  lambda_handler            = "oqtopus_cloud.user.lambda_function.handler"
  lambda_security_group_ids = data.terraform_remote_state.infrastructure.outputs.security_group.lambda_security_group_ids
  lambda_subnet_ids         = data.terraform_remote_state.infrastructure.outputs.network.private_subnet_ids
  # Case A (auth_mode=oidc): no API Gateway authorizer -- the FastAPI
  # AuthMiddleware verifies the Cognito access token in-app. authorizer_type and
  # the authorizer refs are DERIVED from auth_mode so a rollback to "aws" flips
  # everything back to the Lambda authorizer consistently (the module is kept
  # for exactly that; delete it once case A is verified stable).
  authorizer_type         = var.user_api_auth_mode == "aws" ? "LAMBDA" : "NONE"
  lambda_authorizer_arn   = var.user_api_auth_mode == "aws" ? module.lambda_auth.lambda_auth_arn : ""
  lambda_authorizer_alias = var.user_api_auth_mode == "aws" ? module.lambda_auth.lambda_auth_alias_name : ""
  # The rollback authorizer accepts either Authorization or Q-API-Token.
  # Disable caching so API Gateway does not require one identity-source header.
  lambda_authorizer_cache_ttl_seconds = 0
  cognito_user_pool_arns              = [data.terraform_remote_state.infrastructure.outputs.user_cognito.user_pool_arn]
  # ListUsers (case-A Q-API-Token existence check) is granted to the User API only.
  enable_cognito_list_users              = true
  client_cognito_user_pool_id            = data.terraform_remote_state.infrastructure.outputs.user_cognito.user_pool_id
  client_cognito_user_pool_web_client_id = data.terraform_remote_state.infrastructure.outputs.user_cognito.user_pool_web_client_id
  power_tools_metrics_namespace          = "user-api"
  power_tools_service_name               = "user-api"
  allow_origins                          = "*" # restrict this depending on the client
  allow_credentials                      = "true"
  allow_methods                          = "GET,POST,PUT,PATCH,DELETE"
  allow_headers                          = "Content-type,Accept,Authorization,Q-API-Token"
  log_level                              = "INFO"
  storage_driver                         = "s3"
  storage_env_vars_s3 = {
    STORAGE_S3_REGION      = var.region
    STORAGE_S3_BUCKET_NAME = data.terraform_remote_state.infrastructure.outputs.s3.s3_bucket_name
  }
  sse_bucket             = data.terraform_remote_state.infrastructure.outputs.s3.s3_bucket_name
  sse_container_log_name = "ssecontainer.log"
  sse_user_program_name  = "userprogram.py"
  sse_zip_file_name      = "sselog_{job_id}.zip"
  allow_deletion         = var.allow_deletion
  editable_fields        = var.editable_fields
  visible_fields         = var.visible_fields
  login_history_enabled  = var.login_history_enabled
  auth_mode              = var.user_api_auth_mode
  # Cognito access-token verification config for AUTH_MODE=oidc (case A). The
  # access token has no `aud`, so bind by client_id + token_use, and resolve the
  # internal users.id via users.cognito_id == sub (OIDC_IDENTITY_RESOLVER).
  lambda_additional_env = {
    OIDC_ISSUER            = local.user_cognito_issuer
    OIDC_JWKS_URL          = "${local.user_cognito_issuer}/.well-known/jwks.json"
    OIDC_CLIENT_ID         = data.terraform_remote_state.infrastructure.outputs.user_cognito.user_pool_web_client_id
    OIDC_TOKEN_USE         = "access"
    OIDC_IDENTITY_RESOLVER = "cognito_sub"
    OIDC_PRINCIPAL_CLAIM   = "sub"
    # AWS authorization policy: besides `approved`, require MFA enabled and that
    # the user still exists in the Cognito User Pool (Q-API-Token path) -- the
    # conditions the Lambda authorizer enforced, now shared in-app. Validated
    # fail-closed at startup against OIDC_IDENTITY_RESOLVER + the pool id below.
    USER_AUTH_POLICY = "cognito"
  }
  api_gateway_log_retention_days = var.api_gateway_log_retention_days
  otel_enabled                   = var.otel_enabled
  otel_exporter_otlp_endpoint    = var.otel_exporter_otlp_endpoint
  otel_collector_layer_arn       = var.otel_collector_layer_arn
  lambda_log_retention_days      = var.lambda_log_retention_days

  # Edge / abuse protection (#4): bound the blast radius now that case A lets
  # every request reach the Lambda and run in-app verification.
  reserved_concurrent_executions = var.user_api_reserved_concurrency
  throttling_rate_limit          = var.user_api_throttling_rate_limit
  throttling_burst_limit         = var.user_api_throttling_burst_limit
  enable_abuse_alarms            = var.user_api_enable_abuse_alarms
  alarm_actions                  = var.alarm_sns_topic_arns
  alarm_4xx_threshold            = var.user_api_alarm_4xx_threshold
  alarm_5xx_threshold            = var.user_api_alarm_5xx_threshold
}

module "provider_api" {
  source = "../modules/api-server"

  product                       = var.product
  org                           = var.org
  env                           = var.env
  identifier                    = "provider"
  region                        = var.region
  db_proxy_endpoint             = data.terraform_remote_state.infrastructure.outputs.db.db_proxy_endpoint
  db_secret_arn                 = data.terraform_remote_state.infrastructure.outputs.db.db_secret_arn
  lambda_handler                = "oqtopus_cloud.provider.lambda_function.handler"
  lambda_security_group_ids     = data.terraform_remote_state.infrastructure.outputs.security_group.lambda_security_group_ids
  lambda_subnet_ids             = data.terraform_remote_state.infrastructure.outputs.network.private_subnet_ids
  authorizer_type               = "NONE"
  require_api_key               = true
  cognito_user_pool_arns        = []
  power_tools_metrics_namespace = "provider-api"
  power_tools_service_name      = "provider-api"
  enable_cors                   = false
  log_level                     = "INFO"
  storage_driver                = "s3"
  storage_env_vars_s3 = {
    STORAGE_S3_REGION      = var.region
    STORAGE_S3_BUCKET_NAME = data.terraform_remote_state.infrastructure.outputs.s3.s3_bucket_name
  }
  sse_bucket                     = data.terraform_remote_state.infrastructure.outputs.s3.s3_bucket_name
  sse_container_log_name         = "ssecontainer.log"
  sse_user_program_name          = "userprogram.py"
  sse_zip_file_name              = "sselog_{job_id}.zip"
  allow_deletion                 = "false"
  editable_fields                = "[]"
  visible_fields                 = "[]"
  login_history_enabled          = "false"
  auth_mode                      = var.provider_api_auth_mode
  api_gateway_log_retention_days = var.api_gateway_log_retention_days
  otel_enabled                   = var.otel_enabled
  otel_exporter_otlp_endpoint    = var.otel_exporter_otlp_endpoint
  otel_collector_layer_arn       = var.otel_collector_layer_arn
  lambda_log_retention_days      = var.lambda_log_retention_days
}

module "admin_api" {
  source = "../modules/api-server"

  product                                = var.product
  org                                    = var.org
  env                                    = var.env
  identifier                             = "admin"
  region                                 = var.region
  db_proxy_endpoint                      = data.terraform_remote_state.infrastructure.outputs.db.db_proxy_endpoint
  db_secret_arn                          = data.terraform_remote_state.infrastructure.outputs.db.db_secret_arn
  lambda_handler                         = "oqtopus_cloud.admin.lambda_function.handler"
  lambda_security_group_ids              = data.terraform_remote_state.infrastructure.outputs.security_group.lambda_security_group_ids
  lambda_subnet_ids                      = data.terraform_remote_state.infrastructure.outputs.network.private_subnet_ids
  cognito_user_pool_arns                 = [data.terraform_remote_state.infrastructure.outputs.admin_cognito.user_pool_arn]
  client_cognito_user_pool_id            = data.terraform_remote_state.infrastructure.outputs.user_cognito.user_pool_id
  client_cognito_user_pool_web_client_id = data.terraform_remote_state.infrastructure.outputs.user_cognito.user_pool_web_client_id
  authorizer_type                        = "COGNITO"
  # Admin keeps the API Gateway Cognito authorizer on AWS (not case A), so the
  # app runs AUTH_MODE=aws and reads the authorizer's claims. Hardcoded, not a
  # variable: AUTH_MODE=oidc here would contradict the Cognito authorizer, which
  # still gates the edge. OIDC admin (role-gated, in-app) is on-prem only.
  auth_mode                     = "aws"
  manage_cognito_user_pool      = true
  power_tools_metrics_namespace = "admin-api"
  power_tools_service_name      = "admin-api"
  allow_origins                 = "*" # restrict this depending on the client
  allow_credentials             = "true"
  allow_methods                 = "GET,POST,PUT,PATCH,DELETE"
  allow_headers                 = "Content-Type,X-Amz-Date,Authorization,X-Amz-Security-Token"
  log_level                     = "INFO"
  storage_driver                = "s3"
  storage_env_vars_s3 = {
    STORAGE_S3_REGION      = var.region
    STORAGE_S3_BUCKET_NAME = data.terraform_remote_state.infrastructure.outputs.s3.s3_bucket_name
  }
  sse_bucket                     = data.terraform_remote_state.infrastructure.outputs.s3.s3_bucket_name
  lambda_timeout                 = 30
  api_gateway_log_retention_days = var.api_gateway_log_retention_days
}

module "user_signup_api" {
  source = "../modules/api-server"

  product                                = var.product
  org                                    = var.org
  env                                    = var.env
  identifier                             = "user_signup"
  region                                 = var.region
  db_proxy_endpoint                      = data.terraform_remote_state.infrastructure.outputs.db.db_proxy_endpoint
  db_secret_arn                          = data.terraform_remote_state.infrastructure.outputs.db.db_secret_arn
  lambda_handler                         = "oqtopus_cloud.user_signup.lambda_function.handler"
  lambda_security_group_ids              = data.terraform_remote_state.infrastructure.outputs.security_group.lambda_security_group_ids
  lambda_subnet_ids                      = data.terraform_remote_state.infrastructure.outputs.network.private_subnet_ids
  authorizer_type                        = "NONE"
  cognito_user_pool_arns                 = [data.terraform_remote_state.infrastructure.outputs.user_cognito.user_pool_arn]
  client_cognito_user_pool_id            = data.terraform_remote_state.infrastructure.outputs.user_cognito.user_pool_id
  client_cognito_user_pool_web_client_id = data.terraform_remote_state.infrastructure.outputs.user_cognito.user_pool_web_client_id
  manage_cognito_user_pool               = true
  power_tools_metrics_namespace          = "user_signup-api"
  power_tools_service_name               = "user_signup-api"
  allow_origins                          = "*" # restrict this depending on the client
  allow_credentials                      = "true"
  allow_methods                          = "POST,PUT"
  allow_headers                          = "Content-type,Accept"
  log_level                              = "INFO"
  api_gateway_log_retention_days         = var.api_gateway_log_retention_days
}

module "pending_jobs_updater" {
  source = "../modules/worker"

  product                       = var.product
  org                           = var.org
  env                           = var.env
  identifier                    = "pending-jobs-updater"
  region                        = var.region
  db_proxy_endpoint             = data.terraform_remote_state.infrastructure.outputs.db.db_proxy_endpoint
  db_secret_arn                 = data.terraform_remote_state.infrastructure.outputs.db.db_secret_arn
  lambda_handler                = "oqtopus_cloud.worker.pending_jobs_updater.lambda_function.lambda_handler"
  lambda_security_group_ids     = data.terraform_remote_state.infrastructure.outputs.security_group.lambda_security_group_ids
  lambda_subnet_ids             = data.terraform_remote_state.infrastructure.outputs.network.private_subnet_ids
  power_tools_metrics_namespace = "pending-jobs-updater"
  power_tools_service_name      = "pending-jobs-updater"
  allow_origins                 = "*"
  allow_credentials             = "true"
  allow_methods                 = "*"
  allow_headers                 = "*"
  log_level                     = "INFO"
  count_pending_jobs_since      = "10 days"
}

module "lambda_version_cleaner" {
  source = "../modules/maintenance"

  product                   = var.product
  org                       = var.org
  env                       = var.env
  identifier                = "lambda-version-cleaner"
  region                    = var.region
  lambda_handler            = "oqtopus_cloud.maintenance.lambda_version_cleaner.lambda_function.lambda_handler"
  log_level                 = "DEBUG"
  lambda_log_retention_days = var.lambda_log_retention_days
}

module "vpc_endpoint" {
  source = "../modules/vpc-endpoint"

  product                           = var.product
  org                               = var.org
  env                               = var.env
  region                            = var.region
  vpc_id                            = data.terraform_remote_state.infrastructure.outputs.network.vpc_id
  lambda_subnet_ids                 = data.terraform_remote_state.infrastructure.outputs.network.private_subnet_ids
  secret_manager_security_group_ids = data.terraform_remote_state.infrastructure.outputs.security_group.secret_manager_security_group_ids
  cognito_security_group_ids        = data.terraform_remote_state.infrastructure.outputs.security_group.cognito_security_group_ids
  cloudtrail_security_group_ids     = data.terraform_remote_state.infrastructure.outputs.security_group.cloudtrail_security_group_ids
  s3_bucket_name                    = data.terraform_remote_state.infrastructure.outputs.s3.s3_bucket_name

  identifiers = {
    user_api             = module.user_api.iam_role_arn,
    provider_api         = module.provider_api.iam_role_arn,
    admin_api            = module.admin_api.iam_role_arn,
    user_signup_api      = module.user_signup_api.iam_role_arn,
    pending_jobs_updater = module.pending_jobs_updater.iam_role_arn,
    lambda_auth          = module.lambda_auth.iam_role_arn,
  }

  depends_on = [
    module.user_api,
    module.provider_api,
    module.admin_api,
    module.user_signup_api,
    module.pending_jobs_updater
  ]
}

module "deployment_roles" {
  source = "../modules/deployment-roles"

  product        = var.product
  org            = var.org
  env            = var.env
  region         = var.region
  profile        = var.profile
  repository     = var.repository
  github_user    = var.github_user
  branch         = var.branch
  aws_account_id = var.aws_account_id

  enable_terraform_deploy_role = var.enable_terraform_deploy_role
}

module "waf" {
  source = "../modules/waf"

  product = var.product
  org     = var.org
  env     = var.env
  resource_arn_list = [
    module.user_api.api_gateway_stage_arn,
    module.provider_api.api_gateway_stage_arn,
    module.admin_api.api_gateway_stage_arn,
    module.user_signup_api.api_gateway_stage_arn,
  ]
  common_rules_excluded_rules = var.waf_common_rules_excluded_rules
  enable_common_rules         = var.waf_enable_common_rules
  enable_rate_limiting        = var.waf_enable_rate_limiting
  rate_limit                  = var.waf_rate_limit
  cloudwatch_metrics_enabled  = var.waf_cloudwatch_metrics_enabled
  sampled_requests_enabled    = var.waf_sampled_requests_enabled

  depends_on = [
    module.user_api,
    module.provider_api,
    module.admin_api,
    module.user_signup_api,
  ]
}
