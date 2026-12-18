# RubyGems defaults for this image. The Dockerfile installs this as
# rubygems/defaults/ruby.rb in Ruby's site_ruby directory, with @MRW_HOME@
# replaced by the image's home directory.
#
# `gem install` and `bundle install` write to @MRW_HOME@/.gem, on the
# persistent volume, with or without GEM_HOME, and gem executables go in
# @MRW_HOME@/.gem/bin, which is on the image's PATH. Without this, Red Hat's
# defaults would send non-root installs to ~/.local/share/gem/ruby with
# executables in ~/bin (not on PATH), and root installs to /usr/local.
#
# Why this file name: RubyGems loads rubygems/defaults/operating_system.rb
# (the packager's file, which Red Hat's rubygems package provides), then
# rubygems/defaults/#{RUBY_ENGINE}.rb, which nothing else provides for CRuby.
# Loading after Red Hat's file means only these two methods change. Red Hat's
# gem search path, default-gem specifications, and extension directories for
# the RPM-installed gems (/usr/share/gems, /usr/lib64/gems) stay as they are.
module Gem
  class << self
    remove_method :default_dir if method_defined? :default_dir
    remove_method :default_bindir if method_defined? :default_bindir

    def default_dir
      "@MRW_HOME@/.gem"
    end

    def default_bindir
      File.join(default_dir, "bin")
    end
  end
end
