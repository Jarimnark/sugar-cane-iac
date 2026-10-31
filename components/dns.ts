import * as pulumi from "@pulumi/pulumi";
import * as digitalocean from "@pulumi/digitalocean";

export interface DnsArgs {
    environment: "dev" | "prod";
    domain: string;
    targetIp: pulumi.Input<string>;
    enabled: boolean;
}

export interface DnsResult {
    records: digitalocean.DnsRecord[];
    fqdns: string[];
}

/**
 * Creates DigitalOcean DNS A records that point at the stack's droplet IP.
 * The DO zone (digitalocean.Domain) for `args.domain` is created on first use;
 * nameservers must be configured at the registrar (ns1/2/3.digitalocean.com).
 *
 * When `enabled` is false (dev mode without a domain, or prod before domain
 * is finalized), returns empty — nothing in DO DNS is touched.
 */
export function buildDns(args: DnsArgs): DnsResult {
    if (!args.enabled || args.domain === "") {
        return { records: [], fqdns: [] };
    }

    const zone = new digitalocean.Domain(`dns-${args.environment}-zone`, {
        name: args.domain,
        ipAddress: args.targetIp,
    });

    const subdomains = args.environment === "dev"
        ? [
            { name: "staging", fqdn: `staging.${args.domain}` },
            { name: "api.staging", fqdn: `api.staging.${args.domain}` },
        ]
        : [
            { name: "@", fqdn: args.domain },
            { name: "api", fqdn: `api.${args.domain}` },
        ];

    const records = subdomains.map((sub, idx) => new digitalocean.DnsRecord(
        `dns-${args.environment}-${idx}`,
        {
            domain: zone.name,
            type: "A",
            name: sub.name,
            value: args.targetIp,
            ttl: 300,
        },
    ));

    return { records, fqdns: subdomains.map(s => s.fqdn) };
}
