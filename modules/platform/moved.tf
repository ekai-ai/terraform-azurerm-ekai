# v0.1.x had cert-manager as a single instance with reflector inside it;
# without these, Terraform would reinstall both. "from" is the old state's
# address, so reflector is named without an index.
moved {
  from = module.cert-manager
  to   = module.cert-manager[0]
}

moved {
  from = module.cert-manager.helm_release.reflector
  to   = module.reflector.helm_release.reflector
}
