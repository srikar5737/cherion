# Deployment Guide

## Quick Start

### Prerequisites Check

```bash
which terraform aws docker make
```

All should return paths. If not, install missing tools.

### Step-by-Step Deployment

#### 1. Configure AWS Credentials

```bash
aws configure
```

Or set environment variables:
```bash
export AWS_ACCESS_KEY_ID=your-access-key
export AWS_SECRET_ACCESS_KEY=your-secret-key
export AWS_DEFAULT_REGION=us-east-1
```

#### 2. Configure Terraform Variables

```bash
cd terraform
cp terraform.tfvars.example terraform.tfvars
```

Edit `terraform.tfvars`:
- Set `my_ip_cidr` to your IP (use `curl ifconfig.me` to get your IP, then append `/32`)
- Adjust `aws_region` if needed
- Optionally set `key_name` if you have an EC2 key pair

#### 3. Deploy Infrastructure

```bash
make init
make plan
make apply
```

Or manually:
```bash
cd terraform
terraform init
terraform plan
terraform apply
```

**Note**: Write down the outputs, especially `alb_dns_name` and ECR repository URLs.

#### 4. Build and Push Docker Images

```bash
make build-push
```

Or manually:
```bash
./scripts/build-and-push.sh
```

This will:
- Authenticate with ECR
- Build both service images for linux/amd64
- Tag and push to ECR repositories

#### 5. Wait for Instances to Launch

The Auto Scaling Group will launch 2 instances. Wait 3-5 minutes for:
- Instances to launch
- User-data script to complete
- Docker containers to start
- Health checks to pass

Check status:
```bash
cd terraform
terraform output
aws autoscaling describe-auto-scaling-groups \
  --auto-scaling-group-names $(terraform output -raw asg_id | awk -F'/' '{print $NF}') \
  --query 'AutoScalingGroups[0].Instances[*].[InstanceId,LifecycleState,HealthStatus]' \
  --output table
```

#### 6. Verify Deployment

```bash
export ALB_DNS=$(cd terraform && terraform output -raw alb_dns_name)
make verify
```

Or:
```bash
./scripts/verify_endpoints.sh
```

## Troubleshooting

### Instances Not Joining Target Groups

1. Check instance status:
```bash
aws ec2 describe-instances \
  --filters "Name=tag:Name,Values=microservices-deployment-asg-instance" \
  --query 'Reservations[*].Instances[*].[InstanceId,State.Name,PrivateIpAddress]' \
  --output table
```

2. Check target group health:
```bash
TG_ARN=$(cd terraform && terraform output -raw service1_target_group_arn)
aws elbv2 describe-target-health --target-group-arn $TG_ARN
```

3. SSH to instance (if key_name is set):
```bash
INSTANCE_IP=$(aws ec2 describe-instances \
  --filters "Name=tag:Name,Values=microservices-deployment-asg-instance" "Name=instance-state-name,Values=running" \
  --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)

ssh -i ~/.ssh/your-key.pem ubuntu@$INSTANCE_IP

# Check Docker
docker ps
docker compose -f /opt/services/docker-compose.yml ps
docker compose -f /opt/services/docker-compose.yml logs

# Check user-data logs
sudo tail -f /var/log/cloud-init-output.log
```

### Images Not Pulling

1. Verify ECR repositories exist:
```bash
aws ecr describe-repositories --repository-names service1 service2
```

2. Verify images are pushed:
```bash
aws ecr describe-images --repository-name service1
aws ecr describe-images --repository-name service2
```

3. Check IAM role permissions:
```bash
INSTANCE_ID=$(aws ec2 describe-instances \
  --filters "Name=tag:Name,Values=microservices-deployment-asg-instance" "Name=instance-state-name,Values=running" \
  --query 'Reservations[0].Instances[0].InstanceId' --output text)

aws ec2 describe-instances --instance-ids $INSTANCE_ID \
  --query 'Reservations[0].Instances[0].IamInstanceProfile.Arn'
```

### ALB Returning 502/503

1. Check target group health:
```bash
ALB_ARN=$(cd terraform && terraform output -raw alb_arn)
aws elbv2 describe-target-groups --load-balancer-arn $ALB_ARN

TG_ARN=$(cd terraform && terraform output -raw service1_target_group_arn)
aws elbv2 describe-target-health --target-group-arn $TG_ARN
```

2. Verify security groups allow traffic:
```bash
ALB_SG=$(cd terraform && terraform output -raw alb_security_group_id)
EC2_SG=$(cd terraform && terraform output -raw ec2_security_group_id)

aws ec2 describe-security-groups --group-ids $ALB_SG
aws ec2 describe-security-groups --group-ids $EC2_SG
```

3. Test directly on instance:
```bash
# SSH to instance and test
curl http://localhost:5000/health
curl http://localhost:5001/health
```

## Testing Auto Scaling

### Trigger Scale-Out

1. Generate load (from your machine):
```bash
ALB_DNS=$(cd terraform && terraform output -raw alb_dns_name)
for i in {1..1000}; do
  curl -s http://$ALB_DNS/service1 > /dev/null &
done
```

2. Monitor ASG:
```bash
ASG_NAME=$(cd terraform && terraform output -raw asg_id | awk -F'/' '{print $NF}')
watch -n 5 "aws autoscaling describe-auto-scaling-groups \
  --auto-scaling-group-names $ASG_NAME \
  --query 'AutoScalingGroups[0].[DesiredCapacity,MinSize,MaxSize]' \
  --output table"
```

3. Check CloudWatch alarms:
```bash
aws cloudwatch describe-alarms \
  --alarm-names microservices-deployment-cpu-high \
  --query 'MetricAlarms[0].[AlarmName,StateValue,StateReason]' \
  --output table
```

### Manual Scale Test

```bash
ASG_NAME=$(cd terraform && terraform output -raw asg_id | awk -F'/' '{print $NF}')
aws autoscaling set-desired-capacity \
  --auto-scaling-group-name $ASG_NAME \
  --desired-capacity 3

aws autoscaling describe-scaling-activities \
  --auto-scaling-group-name $ASG_NAME \
  --max-records 10
```

## Cleanup

### Full Cleanup

```bash
make clean
```

Or manually:
```bash
cd terraform
terraform destroy
```

### Manual ECR Cleanup (if needed)

```bash
aws ecr delete-repository --repository-name service1 --force
aws ecr delete-repository --repository-name service2 --force
```

### Verify Cleanup

```bash
aws ec2 describe-instances --filters "Name=tag:Name,Values=microservices-deployment*"
aws ec2 describe-vpcs --filters "Name=tag:Name,Values=microservices-deployment*"
aws ecr describe-repositories --repository-names service1 service2 2>&1 | grep -i "does not exist" || echo "Repositories still exist"
```

## Cost Estimation

Approximate monthly costs (us-east-1):
- 2x t2.micro instances: ~$15/month (free tier eligible)
- 2x NAT Gateways: ~$65/month
- ALB: ~$16/month
- Data transfer: Variable

**Total**: ~$96/month + data transfer

**Cost Optimization**: Use NAT Instances instead of NAT Gateways for non-production (~$5/month savings per NAT).

## Security Checklist

- [x] EC2 instances in private subnets
- [x] Security groups restrict ingress
- [x] IAM roles use least-privilege
- [x] ECR image scanning enabled
- [x] ALB in public subnets only
- [x] SSH access restricted to your IP
- [x] No hardcoded credentials
- [x] All variables externalized

## Next Steps (Future Enhancements)

1. **CI/CD Pipeline**: Add GitHub Actions or GitLab CI
2. **Monitoring**: Add CloudWatch dashboards and alarms
3. **Logging**: Centralized logging with CloudWatch Logs
4. **SSL/TLS**: Add ACM certificate and HTTPS listener
5. **WAF**: Add AWS WAF for additional security
6. **Container Registry**: Consider ECR lifecycle policies
7. **Backup**: Add ECR image replication
8. **Multi-Region**: Deploy to multiple regions
