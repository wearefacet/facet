# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

# The suite never resolves DNS. This resolver answers IP literals from their
# text and reports every other host as unresolved, so no example depends on
# the host DNS or pays a cold NXDOMAIN lookup. Specs that exercise a resolved
# hostname install a canned mapping instead (`with_fake_resolver`).
require "../../src/webhook/target_check"

module SpecDnsFreeResolver
  RESOLVER = ->(host : String) do
    probe = host.starts_with?('[') && host.ends_with?(']') ? host[1..-2] : host
    if Socket::IPAddress.parse_v4_fields?(probe) || Socket::IPAddress.parse_v6_fields?(probe)
      [Socket::IPAddress.new(probe, 0)]
    else
      [] of Socket::IPAddress
    end
  end

  def self.install : Nil
    Facet::Webhook::TargetCheck.resolver = RESOLVER
    nil
  end
end
