# RubyGems defaults for this image. The Dockerfile's ruby stage installs this
# as rubygems/defaults/operating_system.rb, which RubyGems loads at startup,
# with @MRW_HOME@ replaced by the image's home directory.
#
# `gem install` and `bundle install` write to @MRW_HOME@/.gem, on the
# persistent volume, with or without GEM_HOME. Without this, a process started
# without the image's environment (a runtime with its own fixed PATH and no
# GEM_HOME) would try to install into /opt/ruby, which may be read-only. The
# gems that ship with Ruby stay in /opt/ruby and remain visible.
module Gem
  class << self
    alias_method :mrw_ruby_default_dir, :default_dir
    alias_method :mrw_ruby_default_path, :default_path

    def default_dir
      "@MRW_HOME@/.gem"
    end

    def default_bindir
      File.join(default_dir, "bin")
    end

    # Ruby's default gems (bundler, json, ...) stay where Ruby installed them.
    def default_specifications_dir
      File.join(mrw_ruby_default_dir, "specifications", "default")
    end

    # Search order: user installs, @MRW_HOME@/.gem, then the gems bundled with Ruby.
    def default_path
      mrw_ruby_default_path + [mrw_ruby_default_dir]
    end
  end
end
