[Этап 3. Развёртывание, производительность и доступность](./!docs/experiments/README.md)

### Задание
Разработать систему учета посетителей в спортклубе. Имеются различные планы посещений: неограниченный,
только в первой половине дня, только во второй половине дня, 3 раза в неделю. По идентификатору
посетителя, дате, времени и истории посещений принимается индивидуальное решение о допуске в
клуб. Реализовать операции: регистрация посетителя и тарифного плана, регистрация посещения с
проверкой доступа.

### Модель предметной области
![](./!docs/DomainDiagram.svg)

### Случаи использования (use cases)
- Регистрация посетителя (Member)
- Регистрация тарифного плана (RatePlan)
- Назначение тарифного плана (RatePlan) на посетителя (Member)
- Регистрация посещения (Attendance) с проверкой доступа
- Поиск пользователя по email-адресу
- Обновление цены тарифного плана
- Поиск тарифных планов (RatePlan)
- Удаление тарифного плана (RatePlan)
- Регистрация нового администратора
- Аутентификация администратора

Подробнее: [документация случаев использования](!docs/UseCases.md).

Также в папке [!docs](./!docs/) расположены [диаграммы классов](!docs/classesDiagrams/) (по одной на каждый микросервис) и [диаграммы последовательности](!docs/sequenceDiagrams/).

### Разработанные микросервисы

| Сервис | Порт | Описание                                                                                          |
|--------|------|---------------------------------------------------------------------------------------------------|
| Gateway | 8080 | API-шлюз: маршрутизация, проверка JWT администратора, повтор GET-запросов, CircuitBreaker         |
| Auth Service | 8081 | Регистрация и аутентификация администраторов                                                      |
| Member Service | 8082 | Регистрация посетителей и учет посещений, работа с абонементами (подписками)                      |
| RatePlan Service | 8083 | Создание, обновление и деактивация тарифных планов, публикация событий в очередь (outbox паттерн) |

Все запросы через gateway, кроме `/api/auth/**`, требуют заголовок `Authorization: Bearer <JWT>`, полученный при входе администратора.

### Запуск

Запуск всего приложения через Docker Compose: `docker compose up --build`

Запуск вручную:
1. Поднять базы данных и Kafka: `docker compose up -d auth-db member-db rateplan-db kafka`
2. Запустить микросервисы и Gateway:
  - `./gradlew gateway:bootRun`
  - `./gradlew auth-service:bootRun`
  - `./gradlew member-service:bootRun`
  - `./gradlew rateplan-service:bootRun`

### Распределённая архитектура

Целевая архитектура описана диаграммами в [!docs/architecture](./!docs/architecture/). Манифесты Kubernetes лежат в [deploy/k8s](./deploy/k8s/):

| Компонент | Реализация |
|-----------|------------|
| Балансировщик | Nginx Ingress (2 реплики) → Service gateway |
| Микросервисы | Deployment по 2 реплики, HPA для gateway (2..4) и member-service (2..6), PodDisruptionBudget, health-пробы Actuator |
| СУБД | PostgreSQL 17, кластер Patroni (Zalando postgres-operator): primary + 2 реплики, одна синхронная |
| Брокер сообщений | Kafka 3.9 (Strimzi, KRaft): 3 узла, топик `rateplan-events` с 3 партициями, RF=3, `min.insync.replicas=2` |

Развёртывание (нужны `kubectl`, `helm` и доступ к кластеру):
1. Собрать образы: `docker compose build` (образы `sports-club/*:latest`). Для локального кластера kind их нужно загрузить командой `kind load docker-image`, для облачного кластера их нужно опубликовать в реестр и указать в [kustomization.yaml](./deploy/k8s/app/kustomization.yaml).
2. Установить операторы и развернуть систему: `./deploy/install.sh` (для кластера без LoadBalancer `INGRESS_SERVICE_TYPE=NodePort ./deploy/install.sh`).
3. Если порт 8080 не проброшен, открыть доступ к Ingress: `kubectl -n ingress-nginx port-forward service/ingress-nginx-controller 8080:80`.

### Нагрузка и отказы

- [Модель нагрузки](./!docs/models/load-model.md), генератор [tests/load/load.js](./tests/load/load.js) (k6):
  `k6 run -e BASE_URL=http://localhost:8080 -e RATE=2 -e DURATION=2m tests/load/load.js`
- [Модель отказов](./!docs/models/failure-model.md), скрипт [tests/faults/failures.sh](./tests/faults/failures.sh):
  `./tests/faults/failures.sh --target postgres-primary --count 3 --interval 60`

При испытаниях с отказами запускать оба скрипта одновременно. Для k6 задать `MODE=fault`.

### OpenAPI / Swagger UI

Документация каждого микросервиса доступна через Swagger UI.

| Сервис            | Swagger UI | OpenAPI yaml                           |
|-------------------|-----------|----------------------------------------|
| Auth microservice | http://localhost:8081/swagger-ui.html | http://localhost:8081/v3/api-docs.yaml |
| Member microservice    | http://localhost:8082/swagger-ui.html | http://localhost:8082/v3/api-docs.yaml |
| RatePlan microservice  | http://localhost:8083/swagger-ui.html | http://localhost:8083/v3/api-docs.yaml |

Также спецификация openAPI для API микросервисов размещена в репозитории в каталоге [!docs/openapi/](./!docs/openapi/)

### REST API
Подробнее про REST API, предоставляемое сервисами.

#### Auth Service (`/api/auth`)
| Метод | URL | Описание                                 |
|-------|-----|------------------------------------------|
| POST | `/api/auth/register` | Регистрация администратора               |
| POST | `/api/auth/login` | Аутентификация  администратора |
| POST | `/api/auth/confirm` | Подтверждение регистрации администратора |

#### Member Service (`/api/members`, `/api/attendances`)
| Метод | URL | Описание                                  |
|-------|-----|-------------------------------------------|
| GET | `/api/members/{id}` | Поиск посетителя по Id                    |
| GET | `/api/members?email=...` | Поиск посетителя по email                 |
| POST | `/api/members` | Регистрация посетителя                    |
| POST | `/api/members/assign-rate-plan` | Назначение тарифного плана                |
| POST | `/api/attendances` | Регистрация посещения с проверкой доступа |

#### RatePlan Service (`/api/rate-plans`)
| Метод | URL | Описание                               |
|-------|-----|----------------------------------------|
| GET | `/api/rate-plans` | Поиск тарифных планов (с фильтрацией)  |
| GET | `/api/rate-plans/{id}` | Получение тарифного плана по Id        |
| POST | `/api/rate-plans` | Создание тарифного плана               |
| PUT | `/api/rate-plans/{id}/price` | Обновление цены тарифного плана        |
| DELETE | `/api/rate-plans/{id}` | Удаление (деактивация) тарифного плана |

Ответы содержат HATEOAS-ссылки (`_links`) для навигации между ресурсами

[![Review Assignment Due Date](https://classroom.github.com/assets/deadline-readme-button-22041afd0340ce965d47ae6ef1cefeee28c7c493a6346c4f15d667ab976d596c.svg)](https://classroom.github.com/a/v9cQFoXZ)
