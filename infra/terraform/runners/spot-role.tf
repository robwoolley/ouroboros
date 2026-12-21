# EC2 Spot needs the account-wide service-linked role AWSServiceRoleForEC2Spot.
# The Lambdas have no iam permission to create it (and the boundary denies it),
# so it is created here once, or by hand:
#   aws iam create-service-linked-role --aws-service-name spot.amazonaws.com
# One per account, shared by sandbox and prod: create it from one workspace only.
resource "aws_iam_service_linked_role" "spot" {
  count            = var.create_spot_service_linked_role ? 1 : 0
  aws_service_name = "spot.amazonaws.com"
}
