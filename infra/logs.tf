# Consulta guardada de CloudWatch Logs Insights: errores por servicio.
# Cubre los log groups de los 6 servicios, que escriben JSON con los campos level y service (DEV-39).
resource "aws_cloudwatch_query_definition" "errores_por_servicio" {
  name            = "${var.project}-${var.environment}/errores-por-servicio"
  log_group_names = [for s in module.service : s.log_group_name]

  query_string = <<-EOT
    fields @timestamp, service, message
    | filter level = "error"
    | stats count(*) as errores by service
    | sort errores desc
  EOT
}
