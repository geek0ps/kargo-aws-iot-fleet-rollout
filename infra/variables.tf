variable "name" {
  description = "Prefix for every named resource."
  type        = string
  default     = "fleet-demo"
}

variable "region" {
  description = "AWS region."
  type        = string
  default     = "eu-west-2"
}

variable "aws_profile" {
  description = "AWS CLI profile used by Terraform and by `aws eks get-token` for the Kubernetes/Helm providers."
  type        = string
  default     = "labs-dev"
}

variable "vpc_cidr" {
  description = "CIDR for the demo VPC (two public subnets are carved out of it)."
  type        = string
  default     = "10.40.0.0/16"
}

# ---------- EKS ----------

variable "kubernetes_version" {
  description = "EKS Kubernetes version. null = the current EKS default, which is always in standard support (extended support costs 6x more)."
  type        = string
  default     = null
}

variable "node_instance_types" {
  description = "Instance types for the single managed node group. Graviton (arm64) is the cheapest and matches images built on an Apple Silicon laptop."
  type        = list(string)
  default     = ["t4g.large", "m6g.large", "m7g.large"]
}

variable "node_ami_type" {
  description = "AMI type; must match the instance architecture (AL2023_ARM_64_STANDARD or AL2023_x86_64_STANDARD)."
  type        = string
  default     = "AL2023_ARM_64_STANDARD"
}

variable "node_capacity_type" {
  description = "SPOT for rehearsals. Switch to ON_DEMAND for the real talk so an interruption can't kill the demo."
  type        = string
  default     = "SPOT"

  validation {
    condition     = contains(["SPOT", "ON_DEMAND"], var.node_capacity_type)
    error_message = "node_capacity_type must be SPOT or ON_DEMAND."
  }
}

variable "node_count" {
  description = "Desired number of nodes."
  type        = number
  default     = 1
}

variable "admin_principal_arns" {
  description = "Extra IAM role/user ARNs that get cluster-admin. The identity running terraform is always admin."
  type        = list(string)
  default     = []
}

# ---------- Helm chart versions ----------

variable "cert_manager_version" {
  type    = string
  default = "v1.21.3"
}

variable "argo_rollouts_chart_version" {
  type    = string
  default = "2.43.12"
}

variable "kargo_chart_version" {
  type    = string
  default = "1.12.5"
}

# ---------- Workload identities ----------

variable "kargo_project_namespace" {
  description = "Namespace of the Kargo Project. Kargo creates it; the verifier AnalysisRun Jobs run here."
  type        = string
  default     = "fleet-demo"
}

variable "verifier_service_account" {
  type    = string
  default = "verifier"
}

variable "bridge_namespace" {
  type    = string
  default = "fleet-system"
}

variable "bridge_service_account" {
  type    = string
  default = "rollout-bridge"
}

variable "gateways_namespace" {
  type    = string
  default = "gateways"
}

# ---------- IoT fleet ----------

variable "gateways" {
  description = "Simulated gateways: thing name => model (thing type) and rollout group (thing group). The thing name doubles as the MQTT client ID and the store ID."
  type = map(object({
    model = string
    group = string
  }))

  default = {
    "lab-a-01"   = { model = "gw-model-a", group = "lab" }
    "pilot-a-01" = { model = "gw-model-a", group = "pilot-model-a" }
    "pilot-b-01" = { model = "gw-model-b", group = "pilot-model-b" }
    "prod-a-01"  = { model = "gw-model-a", group = "prod-model-a" }
    "prod-a-02"  = { model = "gw-model-a", group = "prod-model-a" }
    "prod-a-03"  = { model = "gw-model-a", group = "prod-model-a" }
    "prod-b-01"  = { model = "gw-model-b", group = "prod-model-b" }
    "prod-b-02"  = { model = "gw-model-b", group = "prod-model-b" }
    "prod-b-03"  = { model = "gw-model-b", group = "prod-model-b" }
  }

  validation {
    condition = alltrue([
      for g in values(var.gateways) :
      contains(["gw-model-a", "gw-model-b"], g.model) &&
      contains(["lab", "pilot-model-a", "pilot-model-b", "prod-model-a", "prod-model-b"], g.group)
    ])
    error_message = "model must be gw-model-a|gw-model-b and group one of lab, pilot-model-a, pilot-model-b, prod-model-a, prod-model-b."
  }
}
