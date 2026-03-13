.PHONY: help init plan apply destroy build-push verify clean check setup deploy package evidence instance-info alb-info

help:
	@echo "Available commands:"
	@echo "  make setup         - Setup and configure"
	@echo "  make deploy        - Full deployment"
	@echo "  make init          - Initialize Terraform"
	@echo "  make plan          - Plan Terraform changes"
	@echo "  make apply         - Apply Terraform changes"
	@echo "  make build-push    - Build and push Docker images"
	@echo "  make verify        - Verify deployment"
	@echo "  make clean         - Clean up resources"
	@echo "  make package       - Create deployment package"
	@echo "  make evidence      - Capture deployment evidence"
	@echo "  make instance-info - Get EC2 instance information"
	@echo "  make alb-info      - Get ALB DNS and test URLs"

setup:
	./scripts/setup.sh

deploy:
	./scripts/deploy.sh

package:
	./package.sh

init:
	cd terraform && terraform init

plan:
	cd terraform && terraform plan

apply:
	cd terraform && terraform apply

destroy:
	cd terraform && terraform destroy

build-push:
	./scripts/build-and-push.sh

verify:
	@if [ -z "$$ALB_DNS" ]; then \
		echo "Error: ALB_DNS environment variable required"; \
		echo "Usage: ALB_DNS=\$$(cd terraform && terraform output -raw alb_dns_name) make verify"; \
		exit 1; \
	fi
	./scripts/verify_endpoints.sh

check:
	@echo "Checking infrastructure status..."
	@cd terraform && terraform output

clean:
	./scripts/cleanup.sh

evidence:
	./scripts/capture-evidence.sh

instance-info:
	./scripts/get-instance-info.sh

alb-info:
	./scripts/get-alb-info.sh
