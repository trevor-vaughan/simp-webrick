require 'puppet/ssl/base'
require 'puppet/indirector'

# Manage certificate requests.
#
# Puppet 8 dropped the indirector from this class.  Puppet has already loaded
# its own definition by the time this file is loaded (ext/rack/config_master.ru
# uses `load` for exactly that reason), so this reopens the class to add the
# indirection back and nothing else: CSR generation and parsing stay Puppet's.
class Puppet::SSL::CertificateRequest < Puppet::SSL::Base
  wraps OpenSSL::X509::Request

  extend Puppet::Indirector
  indirects :certificate_request, :terminus_class => :file, :doc => <<DOC
    This indirection wraps an `OpenSSL::X509::Request` object, representing a certificate request.
    The indirection key is the certificate CN (generally a hostname).
DOC

  # Convert a string into an instance.
  def self.from_s(string)
    super(string, 'foo') # The name doesn't matter
  end

  # Because of how the format handler class is included, this
  # can't be in the base class.
  def self.supported_formats
    [:s]
  end

  # Create a new certificate request with the given content.
  # content can be a string, an OpenSSL::X509::Request, or nil.
  def initialize(name)
    super
  end
end
