#!/bin/bash

# Date
date +"%T-%d-%m-%Y"
echo
echo "Running create-instance.sh on $(date)"
echo
echo

# Hard coded values
instanceType="t3.small"
echo "InstanceType: $instanceType"
profile="default"
echo "Profile: $profile"
echo
echo "Looking up account values..."
echo


region=""
for (( i=0; i<3; i++ )); do
    region=$(aws ec2 describe-regions --query 'Regions[*].{Name:RegionName}' --output text | grep RegionName | cut -f 2 | sed -n '1p')
    echo "Region: $region"
    vpcId=$(aws ec2 describe-vpcs --region $region --filters "Name=tag:Name,Values=Cafe VPC" --profile $profile | grep VpcId | cut -d '"' -f 4 | sed -n '1p')
    echo "VpcId: $vpcId"
    if [ "$vpcId" != "" ]; then
        break
    fi
done
echo

# Get subnetId
subnetId=$(aws ec2 describe-subnets \
    --filters "Name=tag:Name,Values=Cafe Public Subnet 1" \
    --region $region \
    --query 'Subnets[*].SubnetId' \
    --output text)

echo "SubnetId is: $subnetId"


key=$(aws ec2 describe-key-pairs \
    --region $region \
    --profile $profile)


imageId=$(aws ssm get-parameters \
    --names /aws/service/ami-amazon-linux-latest/amzn2-ami-hvm-x86_64-gp2 \
    --region $region \
    --query 'Parameters[0].[Value]' \
    --output text)


existingEc2Instance=$(aws ec2 describe-instances \
    --filters "Name=tag:Name,Values=casefreeuser" "Name=instance-state-name,Values=running" \
    --region $region \
    --profile $profile \
    --query 'Reservations[*].Instances[*].InstanceId' \
    --output text)

if [[ "$existingEc2Instance" != "" ]]; then
    echo "WARNING: Found existing running EC2 instance with instance ID $existingEc2Instance"
    echo "Whole script will not succeed if it already exists."
    echo "Would you like to delete it? (y/n)"

    validResp=0
    while [ $validResp -eq 0 ]; do
        read answer
        if [[ "$answer" == "Y" || "$answer" == "y" ]]; then
            echo "Terminating instance $existingEc2Instance"
            aws ec2 terminate-instances --instance-ids $existingEc2Instance --region $region --profile $profile
            aws ec2 wait instance-terminated --instance-ids $existingEc2Instance --region $region --profile $profile
            validResp=1
        elif [[ "$answer" == "N" || "$answer" == "n" ]]; then
            echo "Ok, exiting."
            exit 1
        else
            echo "Please reply with Y or N."
        fi
    done

    sleep 10 
fi

# Check for existing cafeSG security Group
existingMpSg=$(aws ec2 describe-security-groups \
    --region $region \
    --query "SecurityGroups[?contains(GroupName, 'cafeSG')]" \
    --profile $profile | grep GroupId | cut -d '"' -f4)

if [[ "$existingMpSg" != "" ]]; then
    echo
    echo "WARNING: Found existing security group with name $existingMpSg."
    echo "This script will not succeed if it already exists."
    echo "Would you like to delete it? [Y/N]"
    echo ">>"

    validResp=0
    while [ $validResp -eq 0 ]; do
        read answer
        if [[ "$answer" == "Y" || "$answer" == "y" ]]; then
            echo "Deleting the existing security group..."
            aws ec2 delete-security-group --group-id $existingMpSg --region $region --profile $profile
            validResp=1
        elif [[ "$answer" == "N" || "$answer" == "n" ]]; then
            echo "Ok, exiting."
            exit 1
        else
            echo "Please reply with Y or N."
        fi
    done

    sleep 10 
fi


echo
echo "Creating a new security group..."
securityGroup=$(aws ec2 create-security-group --group-name "cafeSG" \
    --description "cafeSG" \
    --region $region \
    --vpc-id $vpcId --profile $profile | grep GroupId | cut -d '"' -f4 )
echo "Security Group: $securityGroup"


echo
echo "Opening port 22 in the new security group (only my ip)"
aws ec2 authorize-security-group-ingress \
    --group-id $securityGroup \
    --protocol tcp \
    --port 22 \
    --cidr 45.171.172.155/32 \
    --region $region \
    --profile $profile

echo "Opening port 80 in the new security group"
aws ec2 authorize-security-group-ingress \
    --group-id $securityGroup \
    --protocol tcp \
    --port 80 \
    --cidr 0.0.0.0/0 \
    --region $region \
    --profile $profile

echo
echo "Creating an EC2 instance in $region"
instanceDetails=$(aws ec2 run-instances \
    --image-id $imageId \
    --count 1 \
    --instance-type $instanceType \
    --region $region \
    --subnet-id $subnetId \
    --security-group-ids $securityGroup \
    --tag-specifications 'ResourceType=instance,Tags=[{Key=Name,Value=cafeserver}]' \
    --associate-public-ip-address \
    --iam-instance-profile Name=LabInstanceProfile \
    --profile $profile \
    --user-data file://create-lamp-instance-userdata-v2.txt \
    --key-name $key )


if [[ "$?" -ne "0" ]]; then
    exit 1
fi

echo
echo "Instance Details...."
echo $instanceDetails | python -m json.tool
echo


instanceId=$(echo $instanceDetails | python -m json.tool | grep InstanceId | sed -n 1p | cut -d '"' -f4)
echo "instanceId=$instanceId"
echo

echo "Waiting for a public IP for the new instance..."
pubIp=""
while [[ "$pubIp" == "" ]]; do
    sleep 10
    pubIp=$(aws ec2 describe-instances --instance-id $instanceId --region $region --profile $profile | grep PublicIp | sed -n 1p | cut -d '"' -f4)
done
echo

echo "The public IP of your LAMP instance is: $pubIp"
echo
echo "Download the Key Pair from the Vocareum page."
echo
echo "Then connect using this command (with .pem or .ppk added to the end of the keypair name):"
echo "ssh -i path-to/$key ec2-user@$pubIp"
echo
echo "The website should also become available at"
echo "http://$pubIp/cafe/"
echo
DATE=$(date '+%Y-%m-%d %H:%M:%S')
echo
echo "Done running create-instance.sh at $DATE"
echo
