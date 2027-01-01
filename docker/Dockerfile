FROM quay.io/centos/centos:stream10 AS builder

WORKDIR /home/root/puppetmaster

RUN yum -y install https://yum.voxpupuli.org/openvox8-release-el-10.noarch.rpm \
    && yum -y install openvox-agent \
    && yum -y install libyaml glibc-headers autoconf gcc gcc-c++ glibc-devel readline-devel make automake libtool bison sqlite-devel \
    && /opt/puppetlabs/puppet/bin/gem install msgpack --version '~> 1.8' --no-document \
    && /opt/puppetlabs/puppet/bin/gem install webrick --version '>= 1.8.2, < 2' --no-document \
    && yum clean all

FROM quay.io/centos/centos:stream10

# procps-ng: Puppet runs ps to tell whether a leftover PID file is stale.
RUN yum -y install https://yum.voxpupuli.org/openvox8-release-el-10.noarch.rpm && \
    yum -y install openvox-agent procps-ng && \
    yum clean all

ENV PATH="/opt/puppetlabs/puppet/bin:${PATH}"

COPY --from=builder /opt/puppetlabs/puppet/lib/ruby/gems/3.2.0 /opt/puppetlabs/puppet/lib/ruby/gems/3.2.0

# The master never runs as root, so everything it writes to must already be its own.
# ssl/ca is created here so that a CA certificate mounted into it does not make
# the container runtime create the directory, owned by root.
RUN useradd -m puppet && \
    mkdir -p /etc/puppetlabs/puppet/ssl/ca \
             /opt/puppetlabs/server/data/puppetmaster \
             /var/log/puppetlabs/puppetmaster \
             /var/run/puppetlabs/puppetmaster && \
    chown -R puppet:puppet /etc/puppetlabs/puppet \
                           /opt/puppetlabs/server/data/puppetmaster \
                           /var/log/puppetlabs/puppetmaster \
                           /var/run/puppetlabs/puppetmaster && \
    chmod -R o-rwx /etc/puppetlabs/puppet

# OpenVox Server's location for auth.conf, so an existing file drops in.
COPY lib/puppet/network/request_authorization/default_auth.conf /etc/puppetlabs/puppetserver/conf.d/auth.conf

COPY lib /usr/share/puppet_webrick/lib
COPY puppet_server /usr/share/puppet_webrick/

COPY docker/ca-enrol.sh /usr/local/lib/ca-enrol.sh
COPY docker/master/ca-bootstrap.sh /usr/local/lib/ca-bootstrap.sh
COPY docker/master/entrypoint-webrick.sh /usr/local/entrypoint.sh
RUN chmod +x /usr/local/entrypoint.sh

USER puppet
EXPOSE 8140
ENTRYPOINT ["/usr/local/entrypoint.sh"]
