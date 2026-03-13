# Architecture Documentation

## System Architecture

### High-Level Overview

This microservices deployment implements a scalable, production-ready infrastructure on AWS using Infrastructure as Code (Terraform). The architecture follows AWS Well-Architected Framework principles with emphasis on security, reliability, and cost optimization.

### Component Diagram

```
┌─────────────────────────────────────────────────────────────┐
│                         Internet                             │
└────────────────────────────┬─────────────────────────────────┘
                             │
                             ▼
        ┌──────────────────────────────────────┐
        │  Application Load Balancer (ALB)      │
        │  - Internet-facing                    │
        │  - Public Subnets                     │
        │  - Security Group: 80/443 from 0.0.0.0│
        └──────────────┬───────────────────────┘
                       │
        ┌──────────────┴──────────────┐
        │                             │
        ▼                             ▼
┌───────────────┐            ┌───────────────┐
│ Target Group 1│            │ Target Group 2│
│ Port: 5000    │            │ Port: 5001    │
│ Path: /service1│            │ Path: /service2│
└───────┬───────┘            └───────┬───────┘
        │                            │
        └────────────┬───────────────┘
                     │
                     ▼
        ┌────────────────────────────┐
        │  Auto Scaling Group (ASG)  │
        │  - Min: 2                   │
        │  - Desired: 2               │
        │  - Max: 4                   │
        │  - Health Check: ELB        │
        └────────────┬────────────────┘
                     │
        ┌────────────┴────────────┐
        │                         │
        ▼                         ▼
┌──────────────┐        ┌──────────────┐
│ EC2 Instance │        │ EC2 Instance │
│ Private Subnet│        │ Private Subnet│
│ t2.micro     │        │ t2.micro     │
│              │        │              │
│ Docker Compose│       │ Docker Compose│
│ - Service1:5000│      │ - Service1:5000│
│ - Service2:5001│      │ - Service2:5001│
└──────┬───────┘        └──────┬───────┘
       │                      │
       └──────────┬───────────┘
                  │
                  ▼
        ┌─────────────────┐
        │   NAT Gateway   │
        │   (Public Subnet)│
        └────────┬────────┘
                 │
                 ▼
        ┌─────────────────┐
        │ Internet Gateway │
        └─────────────────┘

┌─────────────────────────────────────────────┐
│         Amazon ECR                          │
│  ┌──────────────┐    ┌──────────────┐      │
│  │ service1:latest│  │ service2:latest│    │
│  └──────────────┘    └──────────────┘      │
└─────────────────────────────────────────────┘
```

## Network Architecture

### VPC Structure

- **VPC CIDR**: 10.0.0.0/16 (configurable)
- **Availability Zones**: 2 (for high availability)

#### Public Subnets
- **Purpose**: Internet-facing resources (ALB, NAT Gateways)
- **CIDR Blocks**: 10.0.1.0/24, 10.0.2.0/24
- **Route Table**: Routes to Internet Gateway
- **Resources**: ALB, NAT Gateways

#### Private Subnets
- **Purpose**: Application servers (EC2 instances)
- **CIDR Blocks**: 10.0.10.0/24, 10.0.20.0/24
- **Route Table**: Routes to NAT Gateway
- **Resources**: EC2 instances (ASG)

### Security Groups

#### ALB Security Group
- **Inbound**:
  - Port 80: 0.0.0.0/0 (HTTP)
  - Port 443: 0.0.0.0/0 (HTTPS)
- **Outbound**: All traffic

#### EC2 Security Group
- **Inbound**:
  - Port 22: Your IP only (SSH)
  - Port 5000: ALB Security Group only (Service1)
  - Port 5001: ALB Security Group only (Service2)
- **Outbound**: All traffic

## Compute Architecture

### Auto Scaling Group

- **Launch Template**: Pre-configured with user-data script
- **Instance Type**: t2.micro (configurable)
- **AMI**: Ubuntu 24.04 LTS
- **Scaling Configuration**:
  - Minimum: 2 instances
  - Desired: 2 instances
  - Maximum: 4 instances
- **Health Check**: ELB health check type
- **Grace Period**: 300 seconds

### Launch Template User-Data

The user-data script performs:
1. System updates
2. Docker installation
3. Docker Compose installation
4. AWS CLI installation
5. ECR authentication
6. Docker Compose file creation
7. Image pull from ECR
8. Container startup

### Container Orchestration

- **Tool**: Docker Compose
- **Services**:
  - Service1: Port 5000
  - Service2: Port 5001
- **Restart Policy**: unless-stopped
- **Image Source**: Amazon ECR

## Load Balancing

### Application Load Balancer

- **Type**: Application Load Balancer (Layer 7)
- **Scheme**: Internet-facing
- **Subnets**: Public subnets (2 AZs)
- **Listener**: Port 80 (HTTP)
- **Default Action**: 404 response

### Target Groups

#### Service1 Target Group
- **Port**: 5000
- **Protocol**: HTTP
- **Health Check Path**: /health
- **Health Check Interval**: 30 seconds
- **Healthy Threshold**: 2
- **Unhealthy Threshold**: 2

#### Service2 Target Group
- **Port**: 5001
- **Protocol**: HTTP
- **Health Check Path**: /health
- **Health Check Interval**: 30 seconds
- **Healthy Threshold**: 2
- **Unhealthy Threshold**: 2

### Routing Rules

- **Path Pattern**: `/service1*` → Service1 Target Group
- **Path Pattern**: `/service2*` → Service2 Target Group
- **Default**: 404 Not Found

## Auto Scaling Policies

### Scale-Out Policy

- **Trigger**: CloudWatch Alarm
- **Metric**: CPUUtilization
- **Threshold**: > 40%
- **Evaluation Periods**: 2
- **Period**: 300 seconds (5 minutes)
- **Action**: Increase capacity by 1
- **Cooldown**: 300 seconds

### Scale-In Policy

- **Trigger**: CloudWatch Alarm
- **Metric**: CPUUtilization
- **Threshold**: < 20%
- **Evaluation Periods**: 2
- **Period**: 300 seconds (5 minutes)
- **Action**: Decrease capacity by 1
- **Cooldown**: 300 seconds

## Container Registry

### Amazon ECR

- **Repositories**: 2 (service1, service2)
- **Image Scanning**: Enabled on push
- **Image Tag Mutability**: MUTABLE
- **Access**: Via IAM roles (least-privilege)

### IAM Permissions

EC2 instances use IAM instance profile with:
- `ecr:GetAuthorizationToken`
- `ecr:BatchCheckLayerAvailability`
- `ecr:GetDownloadUrlForLayer`
- `ecr:BatchGetImage`

## Data Flow

### Request Flow

1. **Client** → Internet
2. **Internet** → Application Load Balancer (Port 80)
3. **ALB** → Path-based routing decision
4. **ALB** → Target Group (Service1 or Service2)
5. **Target Group** → EC2 Instance (Private Subnet)
6. **EC2 Instance** → Docker Container (Service1:5000 or Service2:5001)
7. **Container** → Response
8. **Response** → ALB → Client

### Image Deployment Flow

1. **Developer** → Build Docker image locally
2. **Developer** → Push to ECR (via build-and-push.sh)
3. **ECR** → Store image
4. **EC2 User-Data** → Authenticate with ECR
5. **EC2 User-Data** → Pull image from ECR
6. **Docker Compose** → Start container

## Security Architecture

### Network Security

- **Defense in Depth**: Multiple layers of security
- **Private Subnets**: Compute resources isolated from internet
- **Security Groups**: Stateful firewall rules
- **NAT Gateway**: Outbound-only internet access

### Identity and Access Management

- **IAM Roles**: Instance profiles (no access keys)
- **Least Privilege**: Minimal required permissions
- **No Hardcoded Credentials**: All via IAM roles

### Container Security

- **Image Scanning**: ECR automatic scanning
- **Private Registry**: ECR (not public)
- **No Root Containers**: Application runs as non-root user

## Monitoring and Observability

### CloudWatch Metrics

- **EC2**: CPUUtilization, NetworkIn/Out
- **ALB**: RequestCount, TargetResponseTime
- **ASG**: GroupDesiredCapacity, GroupInServiceInstances

### CloudWatch Alarms

- **CPU High**: Triggers scale-out
- **CPU Low**: Triggers scale-in

### Health Checks

- **ALB Health Checks**: /health endpoint
- **Application Health**: JSON response with status

## Disaster Recovery

### High Availability

- **Multi-AZ Deployment**: Resources across 2 availability zones
- **Auto Scaling**: Automatic instance replacement
- **Health Checks**: Automatic unhealthy instance removal

### Backup and Recovery

- **ECR Images**: Stored in ECR (durable)
- **Infrastructure**: Defined in Terraform (reproducible)
- **Configuration**: Version controlled

## Cost Optimization

### Resource Sizing

- **Instance Type**: t2.micro (free tier eligible)
- **ASG**: Right-sized for workload
- **NAT Gateway**: Consider NAT Instance for cost savings

### Cost Monitoring

- **AWS Cost Explorer**: Track spending
- **Tags**: All resources tagged for cost allocation
- **Reserved Instances**: Consider for long-term workloads

## Scalability

### Horizontal Scaling

- **Auto Scaling Group**: Automatic instance scaling
- **Load Balancer**: Distributes traffic across instances
- **Stateless Services**: Containers are stateless

### Vertical Scaling

- **Instance Type**: Configurable via variables
- **Upgrade Path**: Change instance type in Terraform

## Operational Excellence

### Infrastructure as Code

- **Terraform**: Declarative infrastructure
- **Version Control**: All code in Git
- **Modularity**: Reusable modules
- **Documentation**: Comprehensive README and docs

### Automation

- **User-Data Scripts**: Automated instance configuration
- **Build Scripts**: Automated image building and pushing
- **Verification Scripts**: Automated testing

### Best Practices

- **No Hardcoding**: All values in variables
- **Idempotency**: Terraform ensures idempotent operations
- **Immutable Infrastructure**: New instances replace old ones
- **GitOps Ready**: Can integrate with CI/CD pipelines
