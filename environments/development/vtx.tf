data "external" "vtx" {
  program = ["bash", "${path.module}/vtx.sh"]
}

output "vtx_result" {
  value = data.external.vtx.result
}
