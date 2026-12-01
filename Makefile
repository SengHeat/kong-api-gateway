.PHONY: help init up up-mock down restart logs ps validate keycloak-key token health infra-up infra-down infra-ps

help:      ## Show available commands
	@grep -E '^[a-z-]+:.*##' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-15s %s\n", $$1, $$2}'

init:      ## Create .env from .env.example (if missing) and the shared erp-network
	@test -f .env -a -s .env || cp .env.example .env
	@docker network inspect erp-network >/dev/null 2>&1 || docker network create erp-network >/dev/null

up: init   ## Start Kong
	docker compose up -d

up-mock: init ## Start Kong + mock upstream echo server
	docker compose --profile mock up -d

down:      ## Stop everything
	docker compose --profile mock down

restart:   ## Restart Kong (re-renders and reloads kong.yml)
	docker compose restart kong

logs:      ## Follow Kong logs
	docker compose logs -f kong

ps:        ## Show container status
	docker compose ps

validate: init ## Validate the rendered declarative config
	docker compose run --rm --no-deps kong validate

keycloak-key: ## Fetch Keycloak realm public key into .env (KC=http://localhost:8080)
	@./scripts/fetch-keycloak-key.sh $(KC)

token:     ## Get a Keycloak access token (U=user P=password)
	@./scripts/get-token.sh "$(U)" "$(P)"

INFRA = docker compose -f docker-compose.infra.yml

infra-up: init ## Start the shared infrastructure (MongoDB, RabbitMQ, Redis, MinIO)
	$(INFRA) up -d

infra-down: ## Stop the shared infrastructure (data volumes are kept)
	$(INFRA) down

infra-ps:  ## Show the shared infrastructure's container status
	$(INFRA) ps

health:    ## Check gateway health endpoints
	curl -fsS http://localhost:8000/health && echo
	curl -fsS http://localhost:8100/status/ready && echo
