# Submission Checklist

## Pre-Deployment Setup

- [ ] Run `./scripts/setup.sh` to configure terraform.tfvars
- [ ] Verify AWS credentials are configured: `aws sts get-caller-identity`
- [ ] Ensure you have an EC2 key pair created (or update `key_name` in terraform.tfvars)

## Deployment Steps

1. **Deploy Infrastructure**
   ```bash
   ./scripts/deploy.sh
   ```
   Or manually:
   ```bash
   cd terraform
   terraform init
   terraform plan
   terraform apply
   ```

2. **Build and Push Docker Images**
   ```bash
   ./scripts/build-and-push.sh
   ```

3. **Wait for Instances to be Ready**
   - Wait 3-5 minutes for user-data script to complete
   - Check instance status in AWS Console or via CLI

4. **Verify Deployment**
   ```bash
   export ALB_DNS=$(cd terraform && terraform output -raw alb_dns_name)
   ./scripts/verify_endpoints.sh
   ```

## Required Screenshots/Evidence

### 1. ECR Repository Images
**Screenshot Required:**
- AWS Console → ECR → service1 repository → Images tab
- AWS Console → ECR → service2 repository → Images tab
- Or command output:
  ```bash
  aws ecr describe-images --repository-name service1 --region us-east-1
  aws ecr describe-images --repository-name service2 --region us-east-1
  ```

### 2. Docker Containers Running on EC2 Instances
**Screenshot Required:**
- SSH into one EC2 instance:
  ```bash
  # Get instance IP
  INSTANCE_IP=$(aws ec2 describe-instances \
    --filters "Name=tag:Name,Values=microservices-deployment*" "Name=instance-state-name,Values=running" \
    --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)
  
  # SSH (replace with your key)
  ssh -i your-key.pem ubuntu@$INSTANCE_IP
  
  # Once connected, run:
  docker ps
  docker compose ps
  ```
- Screenshot showing both service1 and service2 containers running

### 3. ALB DNS and curl Responses
**Screenshots/Output Required:**
- ALB DNS name:
  ```bash
  cd terraform
  terraform output alb_dns_name
  ```
- curl responses:
  ```bash
  ALB_DNS=$(cd terraform && terraform output -raw alb_dns_name)
  curl http://$ALB_DNS/service1
  curl http://$ALB_DNS/service2
  curl http://$ALB_DNS/service1/health
  curl http://$ALB_DNS/service2/health
  ```
- Screenshot of browser or terminal showing successful responses

### 4. ASG Scale-Out Event Evidence (Bonus)
**Screenshot Required:**
- AWS Console → EC2 → Auto Scaling Groups → Your ASG → Activity History
- Or command output:
  ```bash
  ASG_NAME=$(cd terraform && terraform output -raw asg_id | awk -F'/' '{print $NF}')
  aws autoscaling describe-scaling-activities --auto-scaling-group-name $ASG_NAME
  ```
- CloudWatch Alarm:
  ```bash
  aws cloudwatch describe-alarms --alarm-names "*cpu-high*"
  ```

### 5. Verification Script Output
**Screenshot Required:**
- Run `./scripts/verify_endpoints.sh` and capture full output showing all checks passing

### 6. Cleanup Confirmation
**After Testing:**
- Run cleanup:
  ```bash
  ./scripts/cleanup.sh
  ```
- Or manually:
  ```bash
  cd terraform
  terraform destroy
  ```
- Screenshot showing successful destruction of all resources
- Note: ECR repositories may need manual deletion if they contain images

## Quick Deployment Commands

```bash
# Full automated deployment
./scripts/setup.sh
./scripts/deploy.sh

# After deployment, get ALB DNS
export ALB_DNS=$(cd terraform && terraform output -raw alb_dns_name)
echo "ALB DNS: http://$ALB_DNS"

# Verify
./scripts/verify_endpoints.sh

# Test endpoints
curl http://$ALB_DNS/service1
curl http://$ALB_DNS/service2
curl http://$ALB_DNS/service1/health
curl http://$ALB_DNS/service2/health
```

## Notes

- Keep all screenshots organized in a folder
- Name screenshots descriptively (e.g., `ecr-service1-images.png`, `docker-ps-output.png`)
- Include command outputs in text files if screenshots don't capture everything
- Document the AWS region used (default: us-east-1)
