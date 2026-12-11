# Installs from v0.1.x had cert-manager as a single module instance, with
# reflector inside it. Without these, Terraform would reinstall both.
# Safe to delete once every install has applied a version with them.
#
# The second block names reflector by its old address, module.cert-manager
# without an index: a moved block's "from" is the address as it is in the
# old state. Terraform resolves the two together: reflector goes to
# module.reflector and everything else in the module to [0] -- checked
# against state written by the old layout (plan: the moves, 0 to change).
moved {
  from = module.cert-manager
  to   = module.cert-manager[0]
}

moved {
  from = module.cert-manager.helm_release.reflector
  to   = module.reflector.helm_release.reflector
}
