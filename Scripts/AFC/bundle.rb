# Copy only the transitive dynamic dependencies of AFC. Keep them replaceable,
# with no absolute references to Homebrew on the user's Mac.
require "macho"
require "fileutils"
app, library, prefix = ARGV
frameworks = File.join(app, "Contents/Frameworks")
licenses = File.join(app, "Contents/Resources/Licenses")
FileUtils.mkdir_p(frameworks)
seen = {}
bundle = lambda do |source, name|
  path = File.realpath(source)
  abort "Conflicting libraries for #{name}" if seen[name] && seen[name] != path
  return if seen[name]
  seen[name] = path
  keg = File.dirname(File.dirname(path))
  notices = Dir.glob(File.join(keg, "{COPYING,LICENSE}*"))
  abort "Missing notices for #{path}" if notices.empty?
  notice_dir = File.join(licenses, File.basename(File.dirname(keg)))
  FileUtils.mkdir_p(notice_dir)
  FileUtils.cp(notices, notice_dir)
  target = File.join(frameworks, name)
  FileUtils.cp(path, target)
  File.chmod(0755, target)
  binary = MachO.open(target)
  binary.change_dylib_id("@rpath/#{name}")
  binary.linked_dylibs.each do |dep|
    next if dep.start_with?("/usr/lib/", "/System/Library/")
    abort "Unexpected dependency #{dep}" unless dep.start_with?(prefix + "/")
    child = File.basename(dep)
    bundle.call(dep, child)
    binary.change_install_name(dep, "@loader_path/#{child}")
  end
  binary.write!
  abort "Failed signing #{target}" unless system("/usr/bin/codesign", "-f", "-s", "-", target)
end
bundle.call(library, "libimobiledevice-1.0.dylib")
