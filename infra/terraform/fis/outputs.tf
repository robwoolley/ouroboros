# Read it when starting the experiment; never write it into git.
output "experiment_template_id" {
  description = "ID of the FIS experiment template."
  value       = aws_fis_experiment_template.spot_interruption.id
}
