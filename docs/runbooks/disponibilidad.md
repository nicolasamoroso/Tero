# Runbook: disponibilidad

Cubre tres alarmas, porque las tres significan "los usuarios reciben errores o hay un servicio caído":

| Alarma | Se dispara cuando | Por qué ese umbral |
|--|--|--|
| `tero-<ambiente>-<publico\|interno>-5xx` | Más de 5 respuestas 5XX de los servicios en 5 minutos, en el ALB público o en el interno | Un error suelto puede ser un request raro; más de 5 en 5 minutos ya es un patrón |
| `tero-<ambiente>-<servicio>-unhealthy` | Al menos una task del servicio no pasa el health check (`/health`) durante 2 minutos seguidos | 2 minutos evita avisar por una task que tarda en arrancar en un deploy |
| `tero-<ambiente>-availability` | La Lambda health-checker ve algún servicio del ALB interno sin responder su `/health` en dos chequeos seguidos (10 minutos), o deja de mandar datos | Es un chequeo desde afuera del servicio, como lo haría un usuario. Sin datos también alarma: si la Lambda no corre, nadie está vigilando |

Para ver qué servicio falló según la Lambda: CloudWatch → Metrics → `Tero/Availability` → `Service` (1 = sano, 0 = caído), o su log:

```bash
aws logs tail /aws/lambda/tero-dev-health-checker --since 30m
```

El ALB público tiene ui y admin; el interno, catalog, carts, orders y checkout. Si salta la alarma del interno pero no la del público, el error está en un servicio de atrás y la ui lo puede estar escondiendo o mostrando como página de error.

## 1. Confirmar y medir el impacto (2 minutos)

- En CloudWatch → Alarms, mirar qué alarmas están en `In alarm` y desde cuándo.
- Abrir el dashboard `tero-<ambiente>` (output `dashboard_url`). El recorrido es alarma → dashboard → logs: arriba se ve qué métrica se fue de rango, y en la última fila (Logs) los errores por servicio y los últimos errores con su mensaje.
- Abrir la tienda (`alb_url` en los outputs de Terraform). Si no carga, el impacto es total.
- Ver qué servicio falla y si sus tasks están corriendo:

```bash
aws ecs describe-services --cluster tero-dev --services ui catalog carts orders checkout admin \
  --query "services[].{servicio:serviceName,deseadas:desiredCount,corriendo:runningCount,deploy:deployments[0].rolloutState}" --output table
```

## 2. Encontrar la causa

| Qué ves | Causa probable | Dónde mirar |
|--|--|--|
| `corriendo` menor que `deseadas`, tasks que se reinician | El contenedor se cae al arrancar (falta una variable, no llega a la base o a Redis) | ECS → el servicio → Events, y los logs de la task |
| El deploy está en `IN_PROGRESS` o `FAILED` | Una imagen nueva que no arranca; el circuit breaker vuelve solo a la versión anterior | ECS → Deployments; Actions → el último run del CD |
| Tasks corriendo pero 5XX | Error de la aplicación o de una dependencia (RDS, Redis, otro servicio) | Logs del servicio |
| Solo catalog, con el chaos activo | Alguien activó `/chaos/status` o `/chaos/health` (prueba de DEV-42) | `GET /chaos/status` en catalog |
| catalog, carts, orders o admin con `password authentication failed` en el log | RDS rotó la contraseña de la base y el servicio sigue con la vieja: ECS se la pasa solo al arrancar la task | Secrets Manager → el secreto de la base → fecha de la última rotación |
| Salta `availability` sin datos y el dashboard no muestra disponibilidad, pero la tienda anda | La Lambda health-checker corre con credenciales de una sesión de Academy anterior y no puede escribir su log (de ahí salen las métricas) | Lambda → Monitor: hay invocaciones pero el log group no tiene streams de hoy |

Logs de los últimos 15 minutos de un servicio:

```bash
aws logs tail /ecs/tero-dev/catalog --since 15m --follow
```

Para ver los errores de todos los servicios juntos, usar la consulta guardada de Logs Insights (DEV-39): CloudWatch → Logs Insights → Queries → `tero-<ambiente>/errores-por-servicio` → Run. Cuenta los eventos con `level = "error"` agrupados por `service`. Los servicios escriben sus logs en JSON desde DEV-39: antes de eso la consulta devuelve vacío.

## 3. Mitigar

- **Fue un deploy:** si el circuit breaker no volvió solo a la versión anterior, la salida definitiva es revertir el commit en develop (`git revert`) y dejar que el CD despliegue. Si urge, se puede volver antes a la revisión anterior de la task definition, sabiendo que el próximo apply de Terraform la pisa:

```bash
aws ecs update-service --cluster tero-dev --service catalog --task-definition tero-dev-catalog:<revisión anterior>
```
- **Una task trabada:** forzar tasks nuevas con la misma imagen.

```bash
aws ecs update-service --cluster tero-dev --service catalog --force-new-deployment
```

- **La base o Redis no responden:** revisar en la consola de RDS y ElastiCache que estén `Available`. En Academy, si el lab se reinició, esperar a que vuelvan.
- **Chaos activo:** apagarlo (`DELETE /chaos/status` y `DELETE /chaos/health` en catalog).
- **Se rotó la contraseña de la base:** volver a desplegar los cuatro servicios que la usan, así las tasks nuevas leen la contraseña actual:

```bash
for s in catalog carts orders admin; do
  aws ecs update-service --cluster tero-dev --service $s --force-new-deployment --query 'service.serviceName' --output text
done
aws ecs wait services-stable --cluster tero-dev --services catalog carts orders admin
```

- **La Lambda health-checker no escribe su log:** forzarle un entorno nuevo con las credenciales de la sesión actual. Es lo que hace `scripts/renovar-credenciales-aws.sh` al final; a mano, subir el timeout 1 segundo y volverlo al original (así Terraform no ve diferencias). La métrica vuelve en la siguiente ejecución y la alarma pasa a OK a los 10 minutos.

```bash
aws lambda update-function-configuration --function-name tero-dev-health-checker --timeout 31 >/dev/null
aws lambda wait function-updated --function-name tero-dev-health-checker
aws lambda update-function-configuration --function-name tero-dev-health-checker --timeout 30 >/dev/null
```

## Rotar la contraseña de la base a mano

RDS la rota sola cada `db_password_rotation_days` días (90 en los tres ambientes, el máximo que acepta Checkov). Para rotarla antes, por ejemplo si se filtró:

```bash
SECRETO=$(aws rds describe-db-instances --db-instance-identifier tero-dev-postgres \
  --query 'DBInstances[0].MasterUserSecret.SecretArn' --output text)
aws secretsmanager rotate-secret --secret-id "$SECRETO"
```

Cuando termina la rotación (un minuto, más o menos), los servicios dejan de poder abrir conexiones nuevas: hay que volver a desplegarlos como en el punto anterior. Conviene hacerlo en un momento sin tráfico.

## 4. Verificar y cerrar

- La alarma vuelve a `OK` sola (llega el mail de OK de SNS). La de 5XX puede tardar hasta 5 minutos, porque mira una ventana de 5 minutos.
- La tienda carga y se puede agregar un producto al carrito.
- Anotar en el canal del equipo qué pasó, la causa y qué se hizo.
