# Microservices Deployment

AWS infrastructure deployment for containerized microservices using Terraform.

## Architecture

- **VPC**: Public and private subnets across 2 availability zones
- **ECR**: Container registry for Docker images
- **EC2**: Auto Scaling Group with Launch Template
- **ALB**: Application Load Balancer with path-based routing
- **Security**: Private subnets, least-privilege IAM, restricted security groups

```
Internet → ALB → Target Groups → EC2 Instances (Private Subnets)
                                    ↓
                                 Docker Containers
                                    ↓
                                 ECR Images
```

## Prerequisites

- AWS CLI configured
- Terraform >= 1.0
- Docker and Docker Buildx
- Bash shell

## Quick Start

### 1. Setup

```bash
./scripts/setup.sh
```

This will check prerequisites and create `terraform/terraform.tfvars` with your IP address.

### 2. Deploy

```bash
./scripts/deploy.sh
```

Or manually:

```bash
cd terraform
terraform init
terraform plan
terraform apply

cd ..
./scripts/build-and-push.sh

export ALB_DNS=$(cd terraform && terraform output -raw alb_dns_name)
./scripts/verify_endpoints.sh
```

### 3. Verify

```bash
export ALB_DNS=$(cd terraform && terraform output -raw alb_dns_name)
./scripts/verify_endpoints.sh
```

Test endpoints:
```bash
curl http://$ALB_DNS/service1
curl http://$ALB_DNS/service2
curl http://$ALB_DNS/service1/health
curl http://$ALB_DNS/service2/health
```

## Using Makefile

```bash
make init      # Initialize Terraform
make plan      # Plan changes
make apply      # Apply infrastructure
make build-push # Build and push Docker images
make verify     # Verify deployment (requires ALB_DNS)
make clean      # Clean up resources
```

## Configuration

Edit `terraform/terraform.tfvars`:

```hcl
aws_region = "us-east-1"
my_ip_cidr = "1.2.3.4/32"  # Your public IP
instance_type = "t2.micro"
asg_min_size = 2
asg_desired_capacity = 2
asg_max_size = 4
```

## Cleanup

```bash
make clean
```

Or manually:
```bash
cd terraform
terraform destroy
```

## Project Structure

```
.
├── terraform/          # Infrastructure as Code
│   ├── main.tf
│   ├── variables.tf
│   ├── outputs.tf
│   └── modules/
│       ├── vpc/
│       ├── ecr/
│       ├── compute/
│       └── alb/
├── scripts/            # Deployment scripts
│   ├── setup.sh
│   ├── deploy.sh
│   ├── build-and-push.sh
│   └── verify_endpoints.sh
├── interview-repo/     # Application code
└── docker-compose.yml  # Container orchestration
```

## Features

- Auto Scaling Group (min: 2, desired: 2, max: 4)
- CloudWatch alarms for CPU-based scaling
- Path-based routing (`/service1`, `/service2`)
- Health checks on `/health` endpoints
- Private subnets for EC2 instances
- Least-privilege IAM roles

## Troubleshooting

### Instances not joining target groups

Wait 3-5 minutes for user-data script to complete. Check instance status:

```bash
aws autoscaling describe-auto-scaling-groups \
  --auto-scaling-group-names $(cd terraform && terraform output -raw asg_id | awk -F'/' '{print $NF}')
```

### Images not pulling

Verify ECR repositories exist and images are pushed:

```bash
aws ecr describe-repositories --repository-names service1 service2
aws ecr describe-images --repository-name service1
```

### ALB returning 502/503

Check target group health:

```bash
TG_ARN=$(cd terraform && terraform output -raw service1_target_group_arn)
aws elbv2 describe-target-health --target-group-arn $TG_ARN
```

## Documentation

- [DEPLOYMENT.md](DEPLOYMENT.md) - Detailed deployment guide
- [ARCHITECTURE.md](ARCHITECTURE.md) - Architecture documentation
