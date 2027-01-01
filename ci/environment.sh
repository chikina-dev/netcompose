# Use identical inputs when producing and reusing CI evidence.
write_environment() {
  git rev-parse HEAD
  xcodebuild -version
  swift --version
  sw_vers -buildVersion
  uname -m
}

write_extended_environment() {
  write_environment
  make model-key
  echo "$NETCOMPOSE_EXPLORE_SECONDS"
}
