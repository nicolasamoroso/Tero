# ADR 0004: ECS Fargate en lugar de EKS

Estado: aceptada

## Contexto
Tero son seis servicios sin estado (ui, admin, catalog, carts, orders y checkout) que hay que desplegar en contenedores. Los datos viven en RDS y ElastiCache (ADR 0002), así que el orquestador solo tiene que ejecutar y reiniciar contenedores. El equipo es de tres personas, el presupuesto de AWS Academy es compartido y limitado, y el laboratorio no deja crear roles de IAM (se usa el `LabRole`) ni namespaces de Cloud Map.

## Decisión
- Los servicios corren en **Amazon ECS con Fargate**, uno por microservicio, definidos en Terraform con el módulo `ecs-service`.
- No hay servidores que administrar: cada task declara su CPU y memoria (256 CPU y 512 MiB en dev y test; 512 CPU y 1024 MiB, con 2 tasks, en prod).
- El servicio de ECS tiene el *deployment circuit breaker* con rollback activado: si las tasks nuevas no arrancan, ECS vuelve solo a la versión anterior.
- Los servicios se llaman entre sí a través de un ALB interno, con un puerto por servicio, porque sin Cloud Map no se puede usar Service Connect ni el service discovery de ECS.

## Alternativas consideradas
- **Amazon EKS (Kubernetes):** es más flexible y portable, pero el plano de control tiene un costo fijo por hora (alrededor de USD 73 por mes por cluster; verificar el precio vigente) y suma conceptos que este proyecto no necesita: manifiestos, ingress controller, nodos o perfiles de Fargate y permisos por servicio, que en Academy chocan con no poder crear roles. Descartada por costo y complejidad.
- **ECS sobre instancias EC2:** obliga a parchar y escalar las instancias. Descartada: Fargate quita ese trabajo.

## Consecuencias
- No hay que parchar ni dimensionar servidores, y el costo es proporcional a las tasks que corren.
- Los despliegues, el rollback automático y los logs (driver `awslogs` hacia CloudWatch) vienen integrados con ECS.
- Queda atado a AWS: no se reutilizan manifiestos de Kubernetes ni su ecosistema (Helm, operadores). Migrar a EKS implicaría reescribir la capa de despliegue, aunque las imágenes de Docker no cambian.
- Sin service discovery hace falta un segundo ALB por ambiente, que suma costo por hora mientras el ambiente está levantado. Por eso conviene destruir los ambientes que no se usan.
- Las tasks usan el `LabRole` del laboratorio para ejecutar y para acceder a AWS, en lugar de roles mínimos por servicio. En un entorno real se separarían.
