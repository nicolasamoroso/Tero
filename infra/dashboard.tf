module "dashboard" {
  source = "./modules/dashboard"

  name         = "${var.project}-${var.environment}"
  region       = var.region
  cluster_name = module.ecs_cluster.cluster_name

  service_names = { for name, svc in module.service : name => svc.service_name }

  load_balancers = {
    publico = module.alb.arn_suffix
    interno = module.internal_alb.arn_suffix
  }

  db_instance_id = module.database.identifier

  # Los widgets de logs usan la misma consulta que la consulta guardada (logs.tf)
  log_group_names = [for s in module.service : s.log_group_name]
  errors_query    = aws_cloudwatch_query_definition.errores_por_servicio.query_string

  # Los mismos servicios que chequea el health-checker
  health_checked_services = sort(keys(local.internal_services))
}
