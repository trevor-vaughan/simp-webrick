require 'openssl'
require 'puppet/network/http'

# A value loaded from files, and loaded again when one of them changes.
#
# A change that cannot be loaded leaves the previous value in use and is
# logged; it is not tried again until the files change once more.  While
# nothing has been loaded yet, a failed load is raised to the caller.
class Puppet::Network::HTTP::FileBacked
  # +what+ names the files' contents in log messages; the block loads them.
  def initialize(files, what, &load)
    @files = files
    @what = what
    @load = load
    @loaded = false
  end

  def value
    states = file_states
    return @value if @loaded && states == @loaded_from

    begin
      value = @load.call
    rescue Puppet::Error, OpenSSL::OpenSSLError => detail
      raise unless @loaded

      Puppet.log_exception(detail, _("Could not load the changed %{what}; still using the previous ones: %{detail}") % { what: @what, detail: detail })
    else
      Puppet.notice _("Loaded %{what} again after a change on disk") % { what: @what } if @loaded
      @value = value
      @loaded = true
    end
    @loaded_from = states
    @value
  end

  private

  # What identifies a file's contents without reading them; a file replaced by
  # rename, as a refreshed CRL is, has a new inode.
  def file_states
    @files.map do |file|
      stat = File.stat(file)
      [stat.ino, stat.mtime, stat.size]
    rescue SystemCallError
      nil
    end
  end
end
