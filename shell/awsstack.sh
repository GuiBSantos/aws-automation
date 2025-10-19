#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# Guilherme Santos | github.com/guiBSantos | linkedin.com/in/guibsantos
# Interactive AWS Stack Creator (VPC + EC2 + optional ASG/ALB/S3) | Possivelmente unica versao do Script 
# Observacao: Feito para aprendizado e automacao basica, revisar antes de usar em producao 
# Requer: AWS CLI, Permissoes configuradas, VPC, ELB, AutoScaling, S3, EC2 EIP, SSM
# ============================================================

# ---------- helpers ----------
confirm() {
  local prompt="${1:-Confirma? (y/n)}"
  while true; do
    read -r -p "$prompt " ans
    case "$ans" in
      [Yy]*) return 0 ;;
      [Nn]*) return 1 ;;
      *) echo "Responda com y ou n." ;;
    esac
  done
}

ask_nonempty() {
  local prompt="$1"
  local var
  while true; do
    read -r -p "$prompt: " var
    if [[ -n "${var}" ]]; then
      echo "$var"
      return 0
    fi
    echo "Valor não pode ser vazio."
  done
}

ask_default() {
  local prompt="$1"
  local def="$2"
  read -r -p "$prompt [$def]: " var || true
  echo "${var:-$def}"
}

ask_choice() {
  local prompt="$1"; shift
  local options=("$@")
  local choice
  echo "$prompt"
  local i=1
  for o in "${options[@]}"; do
    echo "  $i) $o"
    ((i++))
  done
  while true; do
    read -r -p "Escolha [1-${#options[@]}]: " idx
    if [[ "$idx" =~ ^[0-9]+$ ]] && (( idx>=1 && idx<=${#options[@]} )); then
      choice="${options[$((idx-1))]}"
      echo "$choice"
      return 0
    fi
    echo "Escolha inválida."
  done
}

# ---------- pre-checks ----------
if ! command -v aws >/dev/null 2>&1; then
  echo "AWS CLI não encontrado. Instale e configure (aws configure) antes de continuar."
  exit 1
fi

echo "=== Criador de Stack AWS (VPC + EC2 + ASG/ALB/S3) ==="

PROFILE=$(ask_default "Perfil AWS CLI" "default")
REGION=$(ask_default "Região (ex: us-east-1, sa-east-1)" "sa-east-1")

export AWS_PROFILE="$PROFILE"
export AWS_REGION="$REGION"

# ---------- VPC  ----------
USE_EXISTING_VPC="n"
if confirm "Usar VPC existente? (y/n)"; then
  USE_EXISTING_VPC="y"
fi

VPC_ID=""
if [[ "$USE_EXISTING_VPC" == "y" ]]; then
  VPC_ID=$(ask_nonempty "Informe o VPC ID existente (ex: vpc-0abc123...)")
  # Validate
  aws ec2 describe-vpcs --vpc-ids "$VPC_ID" --query 'Vpcs[0].VpcId' --output text >/dev/null
else
  VPC_CIDR=$(ask_default "CIDR da nova VPC" "10.0.0.0/16")
  VPC_NAME=$(ask_default "Nome (tag Name) da VPC" "custom-vpc")
  echo "Criando VPC..."
  VPC_ID=$(aws ec2 create-vpc --cidr-block "$VPC_CIDR" --query 'Vpc.VpcId' --output text)
  aws ec2 create-tags --resources "$VPC_ID" --tags Key=Name,Value="$VPC_NAME"
  echo "Habilitando DNS hostnames..."
  aws ec2 modify-vpc-attribute --vpc-id "$VPC_ID" --enable-dns-hostnames
  echo "VPC criada: $VPC_ID (Name=$VPC_NAME, CIDR=$VPC_CIDR)"
fi

# ---------- Internet / NAT / Subnets ----------
USE_INTERNET="n"
if confirm "A VPC terá acesso à Internet (IGW)? (y/n)"; then
  USE_INTERNET="y"
fi

USE_NAT="n"
if [[ "$USE_INTERNET" == "y" ]]; then
  if confirm "Usar NAT Gateway para subnets privadas? (y/n)"; then
    USE_NAT="y"
  fi
fi

NUM_PUBLIC=$(ask_default "Quantidade de subnets públicas" "1")
NUM_PRIVATE="0"
if [[ "$USE_NAT" == "y" ]]; then
  NUM_PRIVATE=$(ask_default "Quantidade de subnets privadas" "1")
fi

declare -a PUBLIC_SUBNET_IDS=()
declare -a PRIVATE_SUBNET_IDS=()
declare -a AZS=()

readarray -t AZS < <(aws ec2 describe-availability-zones --region "$REGION" --query 'AvailabilityZones[?State==`available`].ZoneName' --output text | tr '\t' '\n')
if [[ ${#AZS[@]} -eq 0 ]]; then
  echo "Não há AZs disponíveis na região $REGION"; exit 1
fi

IGW_ID=""
if [[ "$USE_INTERNET" == "y" && "$USE_EXISTING_VPC" == "n" ]]; then
  echo "Criando Internet Gateway..."
  IGW_ID=$(aws ec2 create-internet-gateway --query 'InternetGateway.InternetGatewayId' --output text)
  aws ec2 attach-internet-gateway --internet-gateway-id "$IGW_ID" --vpc-id "$VPC_ID"
  echo "IGW: $IGW_ID anexado à VPC $VPC_ID"
fi

PUBLIC_RT_ID=""
PRIVATE_RT_ID=""

if [[ "$USE_INTERNET" == "y" && "$USE_EXISTING_VPC" == "n" ]]; then
  PUBLIC_RT_ID=$(aws ec2 create-route-table --vpc-id "$VPC_ID" --query 'RouteTable.RouteTableId' --output text)
  aws ec2 create-tags --resources "$PUBLIC_RT_ID" --tags Key=Name,Value="public-rt"
  aws ec2 create-route --route-table-id "$PUBLIC_RT_ID" --destination-cidr-block "0.0.0.0/0" --gateway-id "$IGW_ID" >/dev/null
  echo "Route Table Pública: $PUBLIC_RT_ID"
fi

ALLOC_EIP_NAT_ID=""
NAT_GW_ID=""
if [[ "$USE_NAT" == "y" && "$USE_EXISTING_VPC" == "n" ]]; then
  PRIVATE_RT_ID=$(aws ec2 create-route-table --vpc-id "$VPC_ID" --query 'RouteTable.RouteTableId' --output text)
  aws ec2 create-tags --resources "$PRIVATE_RT_ID" --tags Key=Name,Value="private-rt"
  echo "Route Table Privada: $PRIVATE_RT_ID"
fi

if (( NUM_PUBLIC > 0 )) && [[ "$USE_EXISTING_VPC" == "n" ]]; then
  for ((i=0; i<NUM_PUBLIC; i++)); do
    CIDR=$(ask_default "CIDR da subnet pública $((i+1))" "10.0.$((i)).0/24")
    AZ="${AZS[$(( i % ${#AZS[@]} ))]}"
    SN_ID=$(aws ec2 create-subnet --vpc-id "$VPC_ID" --cidr-block "$CIDR" --availability-zone "$AZ" --query 'Subnet.SubnetId' --output text)
    aws ec2 modify-subnet-attribute --subnet-id "$SN_ID" --map-public-ip-on-launch
    aws ec2 create-tags --resources "$SN_ID" --tags Key=Name,Value="public-$((i+1))"
    if [[ -n "$PUBLIC_RT_ID" ]]; then
      aws ec2 associate-route-table --route-table-id "$PUBLIC_RT_ID" --subnet-id "$SN_ID" >/dev/null
    fi
    PUBLIC_SUBNET_IDS+=("$SN_ID")
    echo "Subnet pública criada: $SN_ID ($CIDR, $AZ)"
  done
fi


if [[ "$USE_NAT" == "y" && "$USE_EXISTING_VPC" == "n" ]]; then
  if (( ${#PUBLIC_SUBNET_IDS[@]} == 0 )); then
    echo "Para NAT é necessária ao menos uma subnet pública."
    exit 1
  fi
  echo "Alocando Elastic IP para NAT..."
  ALLOC_EIP_NAT_ID=$(aws ec2 allocate-address --domain vpc --query 'AllocationId' --output text)
  echo "Criando NAT Gateway..."
  NAT_GW_ID=$(aws ec2 create-nat-gateway --subnet-id "${PUBLIC_SUBNET_IDS[0]}" --allocation-id "$ALLOC_EIP_NAT_ID" --query 'NatGateway.NatGatewayId' --output text)
  echo "Aguardando NAT Gateway ficar disponível..."
  aws ec2 wait nat-gateway-available --nat-gateway-ids "$NAT_GW_ID"
  aws ec2 create-tags --resources "$NAT_GW_ID" --tags Key=Name,Value="primary-nat"
 
  aws ec2 create-route --route-table-id "$PRIVATE_RT_ID" --destination-cidr-block "0.0.0.0/0" --nat-gateway-id "$NAT_GW_ID" >/dev/null
fi


if (( NUM_PRIVATE > 0 )) && [[ "$USE_EXISTING_VPC" == "n" ]]; then
  for ((i=0; i<NUM_PRIVATE; i++)); do
    CIDR=$(ask_default "CIDR da subnet privada $((i+1))" "10.0.$((100+i)).0/24")
    AZ="${AZS[$(( i % ${#AZS[@]} ))]}"
    SN_ID=$(aws ec2 create-subnet --vpc-id "$VPC_ID" --cidr-block "$CIDR" --availability-zone "$AZ" --query 'Subnet.SubnetId' --output text)
    aws ec2 create-tags --resources "$SN_ID" --tags Key=Name,Value="private-$((i+1))"
    if [[ -n "$PRIVATE_RT_ID" ]]; then
      aws ec2 associate-route-table --route-table-id "$PRIVATE_RT_ID" --subnet-id "$SN_ID" >/dev/null
    fi
    PRIVATE_SUBNET_IDS+=("$SN_ID")
    echo "Subnet privada criada: $SN_ID ($CIDR, $AZ)"
  done
fi

# ---------- Security Group (SC) ----------
CREATE_SG="y"
if confirm "Criar um Security Group dedicado? (y/n)"; then CREATE_SG="y"; else CREATE_SG="n"; fi

SG_ID=""
if [[ "$CREATE_SG" == "y" ]]; then
  SG_NAME=$(ask_default "Nome do Security Group" "app-sg")
  SG_DESC=$(ask_default "Descrição do Security Group" "SG para app")
  SG_ID=$(aws ec2 create-security-group --group-name "$SG_NAME" --description "$SG_DESC" --vpc-id "$VPC_ID" --query 'GroupId' --output text)
  aws ec2 create-tags --resources "$SG_ID" --tags Key=Name,Value="$SG_NAME"
  echo "Security Group criado: $SG_ID ($SG_NAME)"

  while confirm "Adicionar regra de entrada (inbound)? (y/n)"; do
    PORT=$(ask_default "Porta/TCP para liberar" "22")
    CIDR_SRC=$(ask_default "Origem CIDR (ex: 0.0.0.0/0 ou rede específica)" "0.0.0.0/0")
    aws ec2 authorize-security-group-ingress --group-id "$SG_ID" --ip-permissions "IpProtocol=tcp,FromPort=$PORT,ToPort=$PORT,IpRanges=[{CidrIp=$CIDR_SRC,Description=auto}]"
    echo "Ingress TCP $PORT de $CIDR_SRC adicionado."
  done
fi

# ---------- Network ACL (ACL) ----------
CREATE_NACL="n"
if confirm "Criar Network ACL personalizada? (y/n)"; then CREATE_NACL="y"; fi
NACL_ID=""
if [[ "$CREATE_NACL" == "y" ]]; then
  NACL_ID=$(aws ec2 create-network-acl --vpc-id "$VPC_ID" --query 'NetworkAcl.NetworkAclId' --output text)
  aws ec2 create-tags --resources "$NACL_ID" --tags Key=Name,Value="custom-nacl"
  echo "NACL criada: $NACL_ID"
  
  for sn in "${PUBLIC_SUBNET_IDS[@]}"; do
    ASSOC_ID=$(aws ec2 associate-network-acl --network-acl-id "$NACL_ID" --subnet-id "$sn" --query 'NewAssociationId' --output text)
    echo "NACL associada à subnet pública $sn (AssocId $ASSOC_ID)"
  done
  
  aws ec2 create-network-acl-entry --network-acl-id "$NACL_ID" --ingress --rule-number 100 --protocol -1 --rule-action allow --cidr-block 0.0.0.0/0
  aws ec2 create-network-acl-entry --network-acl-id "$NACL_ID" --egress  --rule-number 100 --protocol -1 --rule-action allow --cidr-block 0.0.0.0/0
  echo "Regras padrão allow-all criadas (ingress/egress)."
fi

# ---------- Key Pair ----------
KEY_NAME=$(ask_default "Nome da Key Pair (será criada se não existir)" "my-key")
if ! aws ec2 describe-key-pairs --key-names "$KEY_NAME" >/dev/null 2>&1; then
  if confirm "Key Pair não existe. Criar agora? (y/n)"; then
    aws ec2 create-key-pair --key-name "$KEY_NAME" --query 'KeyMaterial' --output text > "${KEY_NAME}.pem"
    chmod 400 "${KEY_NAME}.pem"
    echo "Key criada e salva em ${KEY_NAME}.pem"
  else
    echo "É necessário que a Key Pair exista para continuar."; exit 1
  fi
fi

# ---------- AMI ----------
AMI_CHOICE=$(ask_choice "Escolha a AMI" "amazon-linux-2 (SSM)" "debian-12 (SSM)" "informar-AMI-ID")
AMI_ID=""
case "$AMI_CHOICE" in
  "amazon-linux-2 (SSM)")
    AMI_ID=$(aws ssm get-parameters --names "/aws/service/ami-amazon-linux-latest/amzn2-ami-hvm-x86_64-gp2" --query 'Parameters[0].Value' --output text)
    ;;
  "debian-12 (SSM)")
    AMI_ID=$(aws ssm get-parameters --names "/aws/service/debian/release/bullseye/latest/amd64" "/aws/service/debian/release/bookworm/latest/amd64" --query 'Parameters[*].Value' --output text | tr '\t' '\n' | tail -n1)
    ;;
  "informar-AMI-ID")
    AMI_ID=$(ask_nonempty "Informe a AMI ID (ex: ami-0abcdef...)")
    ;;
esac
echo "AMI selecionada: $AMI_ID"

# ---------- Instance type, storage, tags ----------
INSTANCE_TYPE=$(ask_default "Tipo da instância" "t3.micro")
VOLUME_SIZE=$(ask_default "Tamanho do EBS (GB)" "8")
DEL_ON_TERM="true"
if confirm "Desativar a opção de EBS sumir ao terminar a instância? (y/n) [y = manter EBS]"; then
  DEL_ON_TERM="false"
fi
TAG_NAME=$(ask_default "Tag Name da instância (prefixo)" "my-ec2")
ASK_MULTI="n"
if confirm "Criar mais de uma instância? (y/n)"; then ASK_MULTI="y"; fi
COUNT="1"
if [[ "$ASK_MULTI" == "y" ]]; then
  COUNT=$(ask_default "Quantidade de instâncias" "2")
fi

# ---------- Placement  ----------
TARGET_SUBNET=""
if (( ${#PUBLIC_SUBNET_IDS[@]} > 0 )); then
  TARGET_SUBNET="${PUBLIC_SUBNET_IDS[0]}"
elif [[ "$USE_EXISTING_VPC" == "y" ]]; then
  TARGET_SUBNET=$(ask_nonempty "Informe uma Subnet ID da VPC alvo para as instâncias")
else
  TARGET_SUBNET=""
fi

# ---------- Elastic IP ----------
USE_EIP_INSTANCE="n"
if confirm "Associar Elastic IP à(s) instância(s)? (y/n)"; then USE_EIP_INSTANCE="y"; fi

# ---------- S3 ----------
USE_S3="n"
if confirm "Criar um bucket S3? (y/n)"; then USE_S3="y"; fi
S3_BUCKET=""
if [[ "$USE_S3" == "y" ]]; then
  S3_BUCKET=$(ask_nonempty "Nome do bucket S3 (globalmente único)")
fi

# ---------- ASG / ALB ----------
USE_ASG="n"
if confirm "Usar Auto Scaling Group? (y/n)"; then USE_ASG="y"; fi
USE_ALB="n"
if confirm "Usar Load Balancer (ALB)? (y/n)"; then USE_ALB="y"; fi

# ---------- Create S3 ----------
if [[ "$USE_S3" == "y" ]]; then
  echo "Criando bucket S3 $S3_BUCKET na região $REGION..."
  if [[ "$REGION" == "us-east-1" ]]; then
    aws s3api create-bucket --bucket "$S3_BUCKET"
  else
    aws s3api create-bucket --bucket "$S3_BUCKET" --create-bucket-configuration LocationConstraint="$REGION"
  fi
  echo "S3 bucket criado: s3://$S3_BUCKET"
fi

# ---------- Launch Template  ----------
echo "Criando Launch Template..."
LT_NAME="${TAG_NAME}-lt-$(date +%s)"
LT_ID=$(aws ec2 create-launch-template \
  --launch-template-name "$LT_NAME" \
  --version-description "v1" \
  --launch-template-data "{
    \"ImageId\":\"$AMI_ID\",
    \"InstanceType\":\"$INSTANCE_TYPE\",
    \"KeyName\":\"$KEY_NAME\",
    \"NetworkInterfaces\":[
      {
        \"AssociatePublicIpAddress\": true,
        \"SubnetId\": \"${TARGET_SUBNET}\",
        \"Groups\": [\"${SG_ID:-}\"]
      }
    ],
    \"BlockDeviceMappings\": [
      {
        \"DeviceName\": \"/dev/xvda\",
        \"Ebs\": {\"VolumeSize\": ${VOLUME_SIZE}, \"VolumeType\": \"gp3\", \"DeleteOnTermination\": ${DEL_ON_TERM} }
      }
    ],
    \"TagSpecifications\": [
      {\"ResourceType\":\"instance\",\"Tags\":[{\"Key\":\"Name\",\"Value\":\"$TAG_NAME\"}]},
      {\"ResourceType\":\"volume\",\"Tags\":[{\"Key\":\"Name\",\"Value\":\"$TAG_NAME-root\"}]}
    ]
  }" \
  --query 'LaunchTemplate.LaunchTemplateId' --output text)
echo "Launch Template criado: $LT_ID"

# ---------- Create instances (if not using ASG) ----------
INSTANCE_IDS=()
if [[ "$USE_ASG" == "n" ]]; then
  echo "Iniciando $COUNT instância(s) com o Launch Template..."
  IDS=$(aws ec2 run-instances \
    --launch-template "LaunchTemplateId=$LT_ID,Version=1" \
    --count "$COUNT" \
    --query 'Instances[*].InstanceId' --output text)
  for id in $IDS; do INSTANCE_IDS+=("$id"); done
  echo "Instâncias: ${INSTANCE_IDS[*]}"
  echo "Aguardando instâncias ficarem em running..."
  aws ec2 wait instance-running --instance-ids "${INSTANCE_IDS[@]}"

  if [[ "$USE_EIP_INSTANCE" == "y" ]]; then
    for id in "${INSTANCE_IDS[@]}"; do
      ALLOC_ID=$(aws ec2 allocate-address --domain vpc --query 'AllocationId' --output text)
      ASSOC_ID=$(aws ec2 associate-address --instance-id "$id" --allocation-id "$ALLOC_ID" --query 'AssociationId' --output text)
      echo "EIP associado à $id (AllocationId=$ALLOC_ID, AssociationId=$ASSOC_ID)"
    done
  fi
fi

# ---------- ALB  ----------
TG_ARN=""
ALB_ARN=""
LISTENER_ARN=""
if [[ "$USE_ALB" == "y" ]]; then
  if (( ${#PUBLIC_SUBNET_IDS[@]} < 1 )) && [[ "$USE_EXISTING_VPC" == "y" ]]; then
    echo "ALB requer subnets (idealmente 2) na VPC. Informe 2 Subnet IDs separadas por espaço:"
    read -r -p "Subnets para ALB: " ALB_SN1 ALB_SN2
    PUBLIC_SUBNET_IDS=("$ALB_SN1" "$ALB_SN2")
  fi
  echo "Criando Target Group..."
  TG_ARN=$(aws elbv2 create-target-group --name "${TAG_NAME}-tg" --protocol HTTP --port 80 --vpc-id "$VPC_ID" --target-type instance --query 'TargetGroups[0].TargetGroupArn' --output text)
  echo "Criando ALB..."
  ALB_ARN=$(aws elbv2 create-load-balancer --name "${TAG_NAME}-alb" --subnets "${PUBLIC_SUBNET_IDS[@]}" ${SG_ID:+ --security-groups "$SG_ID"} --query 'LoadBalancers[0].LoadBalancerArn' --output text)
  echo "Criando Listener na porta 80..."
  LISTENER_ARN=$(aws elbv2 create-listener --load-balancer-arn "$ALB_ARN" --protocol HTTP --port 80 --default-actions "Type=forward,TargetGroupArn=$TG_ARN" --query 'Listeners[0].ListenerArn' --output text)
  echo "ALB criado: $ALB_ARN | TG: $TG_ARN | Listener: $LISTENER_ARN"

  
  if [[ "$USE_ASG" == "n" && ${#INSTANCE_IDS[@]} -gt 0 ]]; then
    for id in "${INSTANCE_IDS[@]}"; do
      aws elbv2 register-targets --target-group-arn "$TG_ARN" --targets Id="$id"
      echo "Instância $id registrada no TG."
    done
  fi
fi

# ---------- ASG  ----------
ASG_NAME=""
if [[ "$USE_ASG" == "y" ]]; then
  DESIRED=$(ask_default "Desired capacity" "2")
  MIN_SIZE=$(ask_default "Min size" "1")
  MAX_SIZE=$(ask_default "Max size" "4")
  
  ASG_SUBNETS=()
  if (( ${#PUBLIC_SUBNET_IDS[@]} > 0 )); then ASG_SUBNETS+=("${PUBLIC_SUBNET_IDS[@]}"); fi
  if (( ${#PRIVATE_SUBNET_IDS[@]} > 0 )); then ASG_SUBNETS+=("${PRIVATE_SUBNET_IDS[@]}"); fi
  if (( ${#ASG_SUBNETS[@]} < 1 )); then
    echo "Informe Subnet IDs (separadas por vírgula) para o ASG:"
    read -r ASG_SUBNETS_CSV
  else
    ASG_SUBNETS_CSV=$(IFS=, ; echo "${ASG_SUBNETS[*]}")
  fi

  ASG_NAME="${TAG_NAME}-asg"
  echo "Criando Auto Scaling Group..."
  CREATE_ARGS=( --auto-scaling-group-name "$ASG_NAME"
                --min-size "$MIN_SIZE" --max-size "$MAX_SIZE" --desired-capacity "$DESIRED"
                --launch-template "LaunchTemplateId=$LT_ID,Version=1"
                --vpc-zone-identifier "$ASG_SUBNETS_CSV" )
  if [[ "$USE_ALB" == "y" && -n "$TG_ARN" ]]; then
    CREATE_ARGS+=( --target-group-arns "$TG_ARN" )
  fi
  aws autoscaling create-auto-scaling-group "${CREATE_ARGS[@]}"
  echo "ASG criado: $ASG_NAME"
fi

# ---------- Elastic IP  ----------
USE_STANDALONE_EIP="n"
if [[ "$USE_EIP_INSTANCE" == "n" && "$USE_NAT" == "n" ]]; then
  if confirm "Deseja alocar um Elastic IP adicional para uso posterior? (y/n)"; then
    USE_STANDALONE_EIP="y"
    EIP_ALLOC=$(aws ec2 allocate-address --domain vpc --query 'AllocationId' --output text)
    echo "Elastic IP alocado (AllocationId=$EIP_ALLOC)"
  fi
fi

# ---------- Summary ----------
echo
echo "==== RESUMO ===="
echo "Perfil: $PROFILE | Região: $REGION"
echo "VPC: $VPC_ID"
[[ -n "${IGW_ID:-}" ]] && echo "IGW: $IGW_ID"
[[ -n "${PUBLIC_RT_ID:-}" ]] && echo "RT Pública: $PUBLIC_RT_ID"
[[ -n "${PRIVATE_RT_ID:-}" ]] && echo "RT Privada: $PRIVATE_RT_ID"
[[ ${#PUBLIC_SUBNET_IDS[@]} -gt 0 ]] && echo "Subnets Públicas: ${PUBLIC_SUBNET_IDS[*]}"
[[ ${#PRIVATE_SUBNET_IDS[@]}