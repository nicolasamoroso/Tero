# ADR 0007: Secrets Manager, con los secretos fuera del código y del state de Terraform

Estado: aceptada

## Contexto
El sistema necesita tres secretos: la contraseña de la base de datos, la contraseña del panel de admin y el secreto con el que el admin firma sus tokens (JWT). El repositorio es público y el state de Terraform, aunque está en un bucket de S3 cifrado, contiene el valor de cualquier atributo que Terraform conozca. Un secreto que pasa por Terraform termina guardado en el state.

## Decisión
- **Base de datos:** RDS genera y guarda la contraseña maestra en Secrets Manager (`manage_master_user_password = true`). Terraform solo conoce el ARN del secreto; el valor nunca pasa por el código ni por el state. RDS además rota esa contraseña sola, cada 90 días (`db_password_rotation_days`, con 90 como máximo y valor por defecto; DEV-55).
- **Panel de admin:** Terraform crea los secretos `admin-password` y `admin-jwt-secret` **vacíos**, sin crear ninguna versión. El valor se carga aparte con el AWS CLI (paso 4 del README).
- Las tasks de ECS reciben los secretos por referencia (`secrets` con el ARN), no como variables de entorno con el valor.
- Los secretos se nombran `tero/<ambiente>/<nombre>`. Los de dev y test se borran al instante al destruir el ambiente; los de prod tienen una ventana de recuperación de 7 días.
- Alrededor de eso: Gitleaks revisa los commits de cada PR, el plan de Terraform se imprime con las IP `/32` tapadas, y `admin_ingress_cidr` y `alarm_email` (datos personales) no van en los `.tfvars` sino por `-var` y por secrets de GitHub.

## Alternativas consideradas
- **`random_password` de Terraform:** más cómodo, pero el valor queda en el state.
- **SSM Parameter Store (SecureString):** es más barato, pero RDS ya integra su contraseña con Secrets Manager y mantener dos servicios para lo mismo no aporta.
- **Variables de entorno en la task definition o en los `.tfvars`:** el valor queda visible en la consola, en el state y en el repositorio. Descartada.

## Consecuencias
- Ningún valor sensible está en git ni en el state, y las tasks nunca ven el secreto en texto en su definición.
- Cada ambiente nuevo exige cargar a mano los dos secretos de admin antes de que el servicio arranque; hasta entonces el deploy falla esperando que los servicios queden estables.
- Cada secreto cuesta por mes (verificar el precio vigente) y se cifra con la clave administrada por AWS, sin clave KMS propia.
- La contraseña de la base se rota sola cada 90 días, pero los servicios la leen una sola vez, al arrancar la task: después de cada rotación hay que volver a desplegarlos, o dejan de poder abrir conexiones nuevas (DEV-55; el procedimiento está en el runbook de disponibilidad).
- La rotación de los secretos de admin es manual (hay que cargar un valor nuevo). Checkov lo saltea con la justificación escrita junto al recurso.
- Con una ventana de recuperación, un secreto borrado sigue reservando su nombre: si se destruye y se recrea un ambiente antes de que venza, falla con "secret scheduled for deletion". En prod hay que forzar el borrado con `--force-delete-without-recovery` antes de volver a crearlo.
