variable "region" {
  description = "AWS region"
  type        = string
  default     = "us-west-1"
}

variable "cluster_name" {
  description = "EKS cluster name"
  type        = string
  default     = "teleport-gateway"
}

variable "cluster_version" {
  description = "Kubernetes version"
  type        = string
  default     = "1.37"
}

variable "node_instance_type" {
  description = "EC2 instance type for worker nodes"
  type        = string
  default     = "t2.micro"
}

variable "node_count" {
  description = "Number of worker nodes"
  type        = number
  default     = 3
}

variable "vpc_id" {
  description = "ID of the existing VPC to deploy into"
  type        = string
}

variable "subnet_ids" {
  description = "IDs of existing public subnets (default route to an internet gateway), spanning at least 2 AZs (required by EKS for the control plane) - used for the cluster's control plane ENIs. Worker nodes go in node_subnet_ids instead"
  type        = list(string)
}

variable "node_subnet_ids" {
  description = "IDs of existing private subnets for the worker nodes, in vpc_id. Their default route must go to a NAT gateway: nodes have no public IPs, so it's their only internet path. The subnets, NAT gateway, and routes are managed out of band of this repo. Use only AZs where the Teleport proxy NLB has a public subnet, or it can't reach the pods"
  type        = list(string)

  validation {
    condition     = length(var.node_subnet_ids) > 0
    error_message = "node_subnet_ids must contain at least one subnet."
  }
}

variable "node_security_group_id" {
  description = "ID of an existing security group (managed out of band of this repo) to attach to worker nodes"
  type        = string
}

variable "resource_tags" {
  description = "Tags added to every AWS resource Terraform creates (via provider default_tags), plus the worker node EC2 instances, EBS volumes, and ENIs launched by the node group, and the Teleport proxy NLB created by the AWS Load Balancer Controller. Appended to - never replacing - each resource's own tags such as Name. Must include instance_metadata_tagging_req, which security requires on every resource"
  type        = map(string)

  validation {
    condition     = trimspace(lookup(var.resource_tags, "instance_metadata_tagging_req", "")) != ""
    error_message = "resource_tags must include a non-empty \"instance_metadata_tagging_req\" tag - security deletes resources without it."
  }
}

variable "dynamodb_backend_table_name" {
  description = "Name of the DynamoDB table used for Teleport cluster state (backend) storage"
  type        = string
}

variable "dynamodb_events_table_name" {
  description = "Name of the DynamoDB table used for Teleport cluster events storage"
  type        = string
}

variable "s3_bucket_name" {
  description = "Name of the S3 bucket used for Teleport storage, accessible by worker nodes"
  type        = string
}

variable "home_ip" {
  description = "Home public IP address (no CIDR suffix) granted access to the EKS API endpoint and the Teleport proxy NLB"
  type        = string
}

variable "office_ip" {
  description = "Office public IP address (no CIDR suffix) granted the same access as home_ip. Optional - leave unset to allow only home_ip"
  type        = string
  default     = null
}

variable "domain_name" {
  description = "Root domain (TLD) you own, e.g. \"example.com\" - DNS for it is hosted elsewhere; only teleport_hostname.domain_name is delegated to Route 53"
  type        = string
}

variable "teleport_hostname" {
  description = "Hostname label for the Teleport proxy - full name is \"<teleport_hostname>.<dns_subdomain>.<domain_name>\", used as the Helm chart's clusterName and its ACME cert name"
  type        = string
  default     = "teleport"
}

variable "dns_subdomain" {
  description = "Subdomain label delegated to its own Route 53 hosted zone (zone name is \"<dns_subdomain>.<domain_name>\", e.g. \"aws.trentonvanderwert.com\") - the Teleport hostname lives one level under this zone so ExternalDNS's TXT ownership records have room to exist as children of the zone instead of colliding with the zone apex"
  type        = string
  default     = "aws"
}

variable "acme_email" {
  description = "Email address registered with Let's Encrypt for ACME certificate notices"
  type        = string
}

variable "teleport_enterprise" {
  description = "Use the Teleport Enterprise image and expect a license - if true, create the \"license\" Secret (kubectl create secret generic license --from-file=license.pem=/path/to/license.pem -n teleport-cluster) BEFORE running helm install; the license file itself is never handled by Terraform"
  type        = bool
  default     = false
}
