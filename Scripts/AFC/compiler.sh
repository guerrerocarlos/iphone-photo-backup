# Sourced by the app, tests and standalone trial.
prefix=${AFC_PREFIX:-$(brew --prefix libimobiledevice)}
plist=${PLIST_PREFIX:-$(brew --prefix libplist)}
if [[ ! -f "$prefix/include/libimobiledevice/afc.h" ]]; then
  echo 'Install the AFC build dependencies with brew install libimobiledevice.' >&2
  exit 1
fi
afc_flags=(-I "$prefix/include" -I "$plist/include" -import-objc-header Scripts/AFC/Bridge.h Scripts/AFC/Reader.swift)
