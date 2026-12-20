output "d1_database_id" {
  description = "ID of the D1 database, for the Worker's binding."
  value       = cloudflare_d1_database.ledger.id
}

output "d1_database_name" {
  description = "Name of the D1 database."
  value       = cloudflare_d1_database.ledger.name
}
