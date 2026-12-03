resource "aws_ecs_cluster" "main" {
  name = local.project
  tags = local.tags
}

resource "aws_cloudwatch_log_group" "app" {
  name              = "/ecs/${local.project}"
  retention_in_days = 30
  tags              = local.tags
}

# --- IAM ---

data "aws_iam_policy_document" "ecs_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
  }
}

# 実行ロール: イメージpull・ログ・シークレット取得
resource "aws_iam_role" "execution" {
  name               = "${local.project}-ecs-execution"
  assume_role_policy = data.aws_iam_policy_document.ecs_assume.json
  tags               = local.tags
}

resource "aws_iam_role_policy_attachment" "execution_base" {
  role       = aws_iam_role.execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

resource "aws_iam_role_policy" "execution_secrets" {
  name = "read-app-secrets"
  role = aws_iam_role.execution.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = ["secretsmanager:GetSecretValue"]
      # toybaco/postiz も読む: トイバコID の合言葉と、投稿画面側へ会社・利用者を
      # 作るための接続情報がここにある
      Resource = [
        aws_secretsmanager_secret.app.arn,
        aws_secretsmanager_secret.postiz.arn,
      ]
    }]
  })
}

# タスクロール: アプリからのS3アクセス
resource "aws_iam_role" "task" {
  name               = "${local.project}-ecs-task"
  assume_role_policy = data.aws_iam_policy_document.ecs_assume.json
  tags               = local.tags
}

resource "aws_iam_role_policy" "task_s3" {
  name = "app-storage"
  role = aws_iam_role.task.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:ListBucket"]
      Resource = [
        aws_s3_bucket.storage.arn,
        "${aws_s3_bucket.storage.arn}/*",
        aws_s3_bucket.inbound_email.arn,
        "${aws_s3_bucket.inbound_email.arn}/*",
      ]
    }]
  })
}

# --- 共通コンテナ設定 ---

locals {
  app_environment = [
    # durable rollback guard(scripts/durable-rollback-guard.py)のFLAGS chatwoot側20名を名前順に置く。
    # 変数はprovision.tf、値はGitHub Environment variable → TF_VAR(未登録は'false')。Rails側は'true'との
    # 一致だけで有効と判定するため"false"は未設定と同じ。guardは同名の重複、secretsのflag、
    # "true"/"false"以外の値を拒否する。app_secretsやschema preflightのtaskへは書かない。
    { name = "TOYBACO_BILLING_INGRESS_ENABLED", value = tostring(var.billing_ingress_enabled) },
    { name = "TOYBACO_GROWTH_FREE_RETURN_ENABLED", value = tostring(var.growth_free_return_enabled) },
    { name = "TOYBACO_GROWTH_RETENTION_ENABLED", value = tostring(var.growth_retention_enabled) },
    { name = "TOYBACO_INBOX_RELEASE_ENABLED", value = tostring(var.inbox_release_enabled) },
    { name = "TOYBACO_INBOX_RETENTION_ENABLED", value = tostring(var.inbox_retention_enabled) },
    { name = "TOYBACO_MANAGED_AUTO_ENABLED", value = tostring(var.managed_auto_enabled) },
    { name = "TOYBACO_OPENING_INGRESS_ENABLED", value = tostring(var.opening_ingress_enabled) },
    { name = "TOYBACO_POSTING_AUTHORITY_ENABLED", value = tostring(var.posting_authority_enabled) },
    { name = "TOYBACO_POSTING_EXECUTION_ENABLED", value = tostring(var.posting_execution_enabled) },
    { name = "TOYBACO_POSTING_PAID_UPGRADE_ENABLED", value = tostring(var.posting_paid_upgrade_enabled) },
    { name = "TOYBACO_POSTING_RELEASE_ENABLED", value = tostring(var.posting_release_enabled) },
    { name = "TOYBACO_POSTING_RENEWAL_ENABLED", value = tostring(var.posting_renewal_enabled) },
    { name = "TOYBACO_POSTING_RETENTION_ENABLED", value = tostring(var.posting_retention_enabled) },
    { name = "TOYBACO_POSTING_STOP_ENABLED", value = tostring(var.posting_stop_enabled) },
    { name = "TOYBACO_RENEWAL_DISPATCH_ENABLED", value = tostring(var.renewal_dispatch_enabled) },
    { name = "TOYBACO_RENEWAL_PROVIDER_SETTLEMENT_ENABLED", value = tostring(var.renewal_provider_settlement_enabled) },
    { name = "TOYBACO_RENEWAL_SETTLEMENT_ENABLED", value = tostring(var.renewal_settlement_enabled) },
    { name = "TOYBACO_SCHEDULED_DOWNGRADE_GRACE_ENABLED", value = tostring(var.scheduled_downgrade_grace_enabled) },
    { name = "TOYBACO_SCHEDULED_GRANT_UPGRADE_ENABLED", value = tostring(var.scheduled_grant_upgrade_enabled) },
    { name = "TOYBACO_SUBSCRIPTION_RECONCILIATION_ENABLED", value = tostring(var.subscription_reconciliation_enabled) },
    { name = "RAILS_ENV", value = "production" },
    { name = "INSTALLATION_ENV", value = "docker" },
    { name = "RAILS_LOG_TO_STDOUT", value = "true" },
    # Rails session/return cookieを常にSecureにしHSTSをapplication側でも返す。
    # Cloudflare側もmax-age=15552000・includeSubDomains・preload offで別途固定する。
    { name = "FORCE_SSL", value = "true" },
    { name = "FRONTEND_URL", value = "https://${local.app_fqdn}" },
    { name = "TOYBACO_DEPLOYMENT_ENVIRONMENT", value = var.deployment_environment },
    { name = "TOYBACO_STRIPE_MODE", value = local.is_production ? "live" : "test" },
    # 新しい開通経路の完了・確認待ちを運営へ知らせる宛先(Growth::OpeningOperations)。旧経路 Lambda の
    # NOTIFY_EMAIL(provision.tf)と同じ値で、staging は fixture 名簿内の通知先だけ(locals.tf の検証と同じ)。
    { name = "TOYBACO_OPERATIONS_EMAIL", value = local.is_production ? "info@qrevo.co.jp" : var.staging_notify_email },
    { name = "TOYBACO_STRIPE_PORTAL_CONFIGURATION", value = var.stripe_portal_configuration },
    { name = "TOYBACO_SUPPORT_OPERATIONS_OWNER_ID", value = lookup(var.support_report_owner_ids, "operations", "") },
    { name = "TOYBACO_SUPPORT_BILLING_OWNER_ID", value = lookup(var.support_report_owner_ids, "billing", "") },
    { name = "DEFAULT_LOCALE", value = "ja" },
    { name = "TZ", value = "Asia/Tokyo" },
    { name = "ENABLE_ACCOUNT_SIGNUP", value = "false" },
    # CASA: 個人API token は遮断し、device session と AgentBot の認証を維持する。
    # 2026-11-10 にN+9配備後の監査0件と本番bot credentialのAgentBot所有を照合済み。
    { name = "TOYBACO_PERSONAL_API_ACCESS_MODE", value = "block" },
    # CE-only 運用。EE の日次ジョブ(ReconcilePlanConfigService)が community プランの
    # ブランド設定を Chatwoot デフォルトへ強制リセットするため、EE コードを無効化する
    { name = "DISABLE_ENTERPRISE", value = "true" },
    { name = "INSTALLATION_NAME", value = "トイバコ" },
    { name = "BRAND_NAME", value = "トイバコ" },
    { name = "BRAND_URL", value = "https://toybaco.jp" },
    { name = "WIDGET_BRAND_URL", value = "https://toybaco.jp" },
    { name = "LOGO", value = "/brand-assets/toybaco-logo-c4.png?v=ivory-20260914" },
    { name = "LOGO_DARK", value = "/brand-assets/toybaco-logo-c4-dark.png?v=ivory-20260914" },
    { name = "LOGO_THUMBNAIL", value = "/brand-assets/toybaco-app-icon-ivory.png" },
    { name = "POSTGRES_HOST", value = aws_db_instance.main.address },
    { name = "POSTGRES_DATABASE", value = "chatwoot" },
    { name = "POSTGRES_USERNAME", value = "chatwoot" },
    # libpq verifies both the RDS root chain and the actual endpoint hostname.
    { name = "PGSSLMODE", value = "verify-full" },
    { name = "PGSSLROOTCERT", value = "/app/config/rds-ca/ap-northeast-1-bundle.pem" },
    # 平文か TLS かは data.tf の redis_tls_enabled(既定 off)。TLS の検証を弱める REDIS_OPENSSL_VERIFY_MODE は置かない。
    { name = "REDIS_URL", value = local.redis_url },
    { name = "ACTIVE_STORAGE_SERVICE", value = "amazon" },
    { name = "S3_BUCKET_NAME", value = aws_s3_bucket.storage.bucket },
    { name = "AWS_REGION", value = "ap-northeast-1" },
    # システムメール送信(SES SMTP)。招待・パスワードリセット等のトランザクショナルのみ。
    # 465 の implicit TLS(SES の TLS Wrapper)で接続直後から TLS にし、平文の SMTP を一切話さない。587 の
    # STARTTLS は固定 upstream の config/initializers/mailer.rb では auto(未提示なら平文で AUTH)しか選べない。
    # mail 2.9.1 は :tls と STARTTLS の同時指定を ArgumentError で拒むため STARTTLS_AUTO は "false" を明示する。
    # 値は deploy の SMTP TLS probe(overlay/app/bin/toybaco-smtp-tls-probe.rb)の期待値と exact 一致させる。
    { name = "SMTP_ADDRESS", value = "email-smtp.ap-northeast-1.amazonaws.com" },
    { name = "SMTP_PORT", value = "465" },
    { name = "SMTP_DOMAIN", value = local.domain },
    { name = "SMTP_AUTHENTICATION", value = "login" },
    { name = "SMTP_TLS", value = "true" },
    { name = "SMTP_ENABLE_STARTTLS_AUTO", value = "false" },
    { name = "SMTP_OPENSSL_VERIFY_MODE", value = "peer" },
    { name = "MAILER_SENDER_EMAIL", value = "トイバコ <no-reply@${local.domain}>" },
    # 受信メール(Chatwoot Channel::Email + ActionMailbox SES ingress)。
    # MX/ルールセットが未整備ならアプリ側が受信箱を作らず fail-closed する。
    { name = "MAILER_INBOUND_EMAIL_DOMAIN", value = local.inbound_email_domain },
    { name = "RAILS_INBOUND_EMAIL_SERVICE", value = "ses" },
    { name = "ACTION_MAILBOX_SES_SNS_TOPIC", value = aws_sns_topic.inbound_email.arn },
    { name = "TOYBACO_INBOUND_EMAIL_MX", value = local.inbound_email_mx_host },
    { name = "TOYBACO_INBOUND_EMAIL_REGION", value = var.aws_region },
    { name = "TOYBACO_INBOUND_EMAIL_BUCKET", value = aws_s3_bucket.inbound_email.bucket },

    # トイバコID: 受信箱のログインで投稿画面にも入れるようにする。
    # 設定が無いうちは機能ごと止まっているので、受信箱の動作には影響しない。
    { name = "TOYBACO_OIDC_CLIENT_ID", value = "toybaco-postiz" },
    { name = "TOYBACO_OIDC_REDIRECT_URIS", value = "https://${local.post_fqdn}/settings" },
    { name = "TOYBACO_OIDC_ISSUER", value = "https://${local.app_fqdn}" },
    { name = "TOYBACO_OIDC_COOKIE_DOMAIN", value = ".${local.domain}" },
    { name = "TOYBACO_POST_URL", value = "https://${local.post_fqdn}" },
    # 参照する2つのAWSCURRENTが変わればrails/sidekiq/migrateも新revisionへして再起動する。
    # version IDは非機密であり、secret本文をtask definitionへ埋め込まない。
    { name = "TOYBACO_APP_SECRET_VERSION", value = aws_secretsmanager_secret_version.app.version_id },
    { name = "TOYBACO_POSTIZ_SECRET_VERSION", value = aws_secretsmanager_secret_version.postiz.version_id },
    # widget の HTTP session の security epoch の下限(統合の commit の時刻、UTC)。web・Cable・worker・migration・runner・
    # ops-rake の全部の Rails へ同じ値を渡し、下げない・起動の時刻から作らない(#623 の widget-http-session-migration)。
    { name = "TOYBACO_WIDGET_SESSION_SECURITY_EPOCH", value = "2026-11-05T01:45:17Z" },
  ]

  app_admin_mfa_environment = var.admin_mfa_required ? [
    { name = "TOYBACO_ADMIN_MFA_REQUIRED", value = "true" },
  ] : []

  # staging だけ、Rails の開通照合(Growth::OpeningTerms)へ Lambda(provision.tf)と同じ fixture 名簿を渡す。
  # 名簿が無いと staging の開通は必ず payment_mismatch になる。production のタスクにはこの変数を置かない。
  app_staging_environment = local.is_production ? [] : [
    { name = "TOYBACO_STAGING_FIXTURE_EMAILS", value = join(",", sort(tolist(var.staging_fixture_emails))) },
  ]

  app_secrets = concat([
    { name = "SECRET_KEY_BASE", valueFrom = "${aws_secretsmanager_secret.app.arn}:SECRET_KEY_BASE::" },
    { name = "POSTGRES_PASSWORD", valueFrom = "${aws_secretsmanager_secret.app.arn}:POSTGRES_PASSWORD::" },
    { name = "SMTP_USERNAME", valueFrom = "${aws_secretsmanager_secret.app.arn}:SMTP_USERNAME::" },
    { name = "SMTP_PASSWORD", valueFrom = "${aws_secretsmanager_secret.app.arn}:SMTP_PASSWORD::" },
    # ご契約内容画面(カスタマーポータルのセッション発行)用の Stripe 制限付きキー
    { name = "TOYBACO_STRIPE_KEY", valueFrom = "${aws_secretsmanager_secret.app.arn}:TOYBACO_STRIPE_KEY::" },
    { name = "TOYBACO_STRIPE_BILLING_WEBHOOK_SECRET", valueFrom = "${aws_secretsmanager_secret.app.arn}:TOYBACO_STRIPE_BILLING_WEBHOOK_SECRET::" },
    { name = "TOYBACO_STRIPE_PACK_WEBHOOK_SECRET", valueFrom = "${aws_secretsmanager_secret.app.arn}:TOYBACO_STRIPE_PACK_WEBHOOK_SECRET::" },
    # 運営通知の 2 本目の宛先(alerts の主宛先 alert_email。個人宛なので平文の env にしない)。会社ドメインの受信箱が届かなくなっても
    # 通知が残るように、Rails が配送時に Bcc で足す(Growth::OpeningOperations::SECONDARY_ENV)。staging は空(fixture 名簿の外へ送らない)。
    { name = "TOYBACO_OPERATIONS_ALERT_EMAIL", valueFrom = "${aws_secretsmanager_secret.app.arn}:TOYBACO_OPERATIONS_ALERT_EMAIL::" },

    # トイバコID の合言葉と、投稿画面側へ会社・利用者を作るための接続情報
    { name = "TOYBACO_OIDC_CLIENT_SECRET", valueFrom = "${aws_secretsmanager_secret.postiz.arn}:OIDC_CLIENT_SECRET::" },
    { name = "TOYBACO_POSTIZ_DATABASE_URL", valueFrom = "${aws_secretsmanager_secret.postiz.arn}:SYNC_DATABASE_URL::" },
  ], local.native_encryption_secrets)

  log_config = {
    logDriver = "awslogs"
    options = {
      awslogs-group         = aws_cloudwatch_log_group.app.name
      awslogs-region        = "ap-northeast-1"
      awslogs-stream-prefix = "app"
    }
  }
}

# --- タスク定義 ---

resource "aws_ecs_task_definition" "rails" {
  family                   = "${local.project}-rails"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 512
  memory                   = 1024
  skip_destroy             = true
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  container_definitions = jsonencode([{
    name             = "rails"
    image            = local.chatwoot_image
    essential        = true
    entryPoint       = ["docker/entrypoints/rails.sh"]
    command          = ["bundle", "exec", "rails", "s", "-p", "3000", "-b", "0.0.0.0"]
    portMappings     = [{ containerPort = 3000, protocol = "tcp" }]
    environment      = concat(local.app_environment, local.app_staging_environment, local.app_admin_mfa_environment)
    secrets          = local.app_secrets
    logConfiguration = local.log_config
  }])

  tags = local.tags
}

# Instagram の token 更新の定期 job(Toybaco::InstagramTokenRefreshJob)の停止の設定。秘密でない値で、sidekiq の task だけへ渡す。
# off の Sidekiq は、起動時にこの cron だけを消し、自分が取った同じ class の job(cron が消える前に積まれた分や retry)は
# API を呼ばずに終える。off が効くのは deploy が成功して全 task が off の revision に替わった後だけで、deploy の失敗で
# 直前の revision(on)へ戻ると、その worker が cron を登録し直す(docs/managed-deploy.md の Instagram の節)。
# off の間も job class を含む image を保つ(class の無い旧 image へ戻すと、残った job が終われない)。
# 値は deploy-managed.yml の plan と apply の両 job へ、同じ Environment の変数から渡す(未設定は on)。
# 宣言をこのファイルに置くのは、bin/toybaco-postiz-gate の Terraform の名簿(TERRAFORM_FILES)を変えないため。
# IAM・network・secret・provider の権限は変えない。
variable "instagram_token_refresh" {
  description = "Sidekiq-only Instagram scheduled refresh control; off stops cron and makes queued jobs no-op."
  type        = string
  default     = "on"

  validation {
    condition     = contains(["on", "off"], var.instagram_token_refresh)
    error_message = "instagram_token_refresh must be on or off."
  }
}

variable "sidekiq_memory_mib" {
  description = "Fargate task memory in MiB for the Sidekiq worker."
  type        = number
  default     = 1024
  nullable    = false

  validation {
    condition     = contains([1024, 2048], var.sidekiq_memory_mib)
    error_message = "Sidekiq memory must be 1024 or 2048 MiB."
  }
}

resource "aws_ecs_task_definition" "sidekiq" {
  family                   = "${local.project}-sidekiq"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 256
  memory                   = var.sidekiq_memory_mib
  skip_destroy             = true
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  container_definitions = jsonencode([{
    name             = "sidekiq"
    image            = local.chatwoot_image
    essential        = true
    command          = ["bundle", "exec", "sidekiq", "-C", "config/sidekiq.yml"]
    environment      = concat(local.app_environment, local.app_staging_environment, local.app_admin_mfa_environment, [{ name = "TOYBACO_INSTAGRAM_TOKEN_REFRESH", value = var.instagram_token_refresh }])
    secrets          = local.app_secrets
    logConfiguration = local.log_config
  }])

  tags = local.tags
}

# Chatwoot migration直前のread-only schema_migrations基線検査。
# task roleを持たず、DB password以外のapplication secretも渡さない。
resource "aws_ecs_task_definition" "chatwoot_schema_preflight" {
  family                   = "${local.project}-chatwoot-schema-preflight"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 256
  memory                   = 512
  execution_role_arn       = aws_iam_role.execution.arn

  container_definitions = jsonencode([{
    name      = "chatwoot-schema-preflight"
    image     = local.chatwoot_image
    essential = true
    command   = ["/app/bin/toybaco-chatwoot-schema-preflight"]
    environment = [
      { name = "PGHOST", value = aws_db_instance.main.address },
      { name = "PGPORT", value = "5432" },
      { name = "PGDATABASE", value = "chatwoot" },
      { name = "PGUSER", value = "chatwoot" },
      { name = "PGSSLMODE", value = "verify-full" },
      { name = "PGSSLROOTCERT", value = "/app/config/rds-ca/ap-northeast-1-bundle.pem" },
      { name = "PGOPTIONS", value = "-c default_transaction_read_only=on" },
      { name = "TOYBACO_CHATWOOT_SCHEMA_BOOTSTRAP", value = "false" },
      { name = "TOYBACO_CHATWOOT_SCHEMA_REQUIRE_TARGET", value = "false" },
      { name = "TOYBACO_APP_SECRET_VERSION", value = aws_secretsmanager_secret_version.app.version_id },
    ]
    secrets = [
      { name = "PGPASSWORD", valueFrom = "${aws_secretsmanager_secret.app.arn}:POSTGRES_PASSWORD::" },
    ]
    logConfiguration = local.log_config
  }])

  tags = local.tags
}

# DBマイグレーション用（デプロイ時に aws ecs run-task で単発実行）
resource "aws_ecs_task_definition" "migrate" {
  family                   = "${local.project}-migrate"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 512
  memory                   = 1024
  skip_destroy             = true
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  container_definitions = jsonencode([{
    name      = "migrate"
    image     = local.chatwoot_image
    essential = true
    command   = ["bundle", "exec", "rails", "db:toybaco_prepare"]
    environment = concat(local.app_environment, local.app_staging_environment, local.app_admin_mfa_environment, [
      { name = "TOYBACO_CHATWOOT_BOOTSTRAP", value = "false" },
    ])
    secrets          = local.app_secrets
    logConfiguration = local.log_config
  }])

  tags = local.tags
}

# --- サービス ---

resource "aws_ecs_service" "rails" {
  name                               = "rails"
  cluster                            = aws_ecs_cluster.main.id
  task_definition                    = aws_ecs_task_definition.rails.arn
  desired_count                      = var.initial_service_desired_count
  launch_type                        = "FARGATE"
  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  network_configuration {
    subnets          = aws_subnet.public[*].id
    security_groups  = [aws_security_group.ecs.id]
    assign_public_ip = true
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.rails.arn
    container_name   = "rails"
    container_port   = 3000
  }

  health_check_grace_period_seconds = 120

  depends_on = [aws_lb_listener.https]

  # Terraform はtask definitionを登録し、標準deploy workflowがmigration後に昇格する。
  # staging初回はdesired_count=0で作成し、同workflowが検証後に1へ上げる。
  lifecycle {
    # Managed capability guard owns automatic rollback after migration/marker inspection.
    ignore_changes = [task_definition, desired_count, deployment_circuit_breaker]
  }

  tags = local.tags
}

resource "aws_ecs_service" "sidekiq" {
  name                               = "sidekiq"
  cluster                            = aws_ecs_cluster.main.id
  task_definition                    = aws_ecs_task_definition.sidekiq.arn
  desired_count                      = var.initial_service_desired_count
  launch_type                        = "FARGATE"
  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  network_configuration {
    subnets          = aws_subnet.public[*].id
    security_groups  = [aws_security_group.ecs.id]
    assign_public_ip = true
  }

  lifecycle {
    # Managed capability guard owns automatic rollback after migration/marker inspection.
    ignore_changes = [task_definition, desired_count, deployment_circuit_breaker]
  }

  tags = local.tags
}
