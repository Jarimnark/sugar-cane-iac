import * as fs from "fs";
import * as path from "path";
import * as pulumi from "@pulumi/pulumi";
import * as digitalocean from "@pulumi/digitalocean";

export interface DropletArgs {
    environment: "dev" | "prod";
    region: string;
    name: string;
    size: string;
    sshKeyFingerprint: pulumi.Input<string>;
    sshPublicKey: string;
    createDroplet: boolean;
}

export interface DropletResult {
    droplet: digitalocean.Droplet | undefined;
    firewall: digitalocean.Firewall | undefined;
    reservedIp: digitalocean.ReservedIp | undefined;
    ipv4: pulumi.Output<string> | undefined;
    id: pulumi.Output<string> | undefined;
}

/**
 * Builds the droplet + firewall (+ reserved IP for prod).
 *
 * DEV STACK IMPORT:
 *   The existing dev droplet (152.42.174.244) must be imported before `pulumi up`.
 *   Run (replace <DROPLET_ID> with the numeric id from `doctl compute droplet list`):
 *
 *     pulumi import digitalocean:index/droplet:Droplet dev-droplet <DROPLET_ID>
 *
 *   The resource is `protect: true` and ignores `image`/`size` drift so Pulumi
 *   never destroys or rebuilds it.
 *
 * PROD STACK:
 *   Only materialized when `sugarcane:createDroplet` is "true". Default is false
 *   so prod stack previews cleanly without charging a cent.
 */
export function buildDroplet(args: DropletArgs): DropletResult {
    if (!args.createDroplet) {
        return {
            droplet: undefined,
            firewall: undefined,
            reservedIp: undefined,
            ipv4: undefined,
            id: undefined,
        };
    }

    const isDev = args.environment === "dev";
    const resourceName = isDev ? "dev-droplet" : "prod-droplet";

    // cloud-init.yaml ships with a `${deploy_ssh_key}` placeholder. Substitute
    // the configured public key before handing the string to the droplet.
    const rawUserData = fs.readFileSync(
        path.join(__dirname, "..", "scripts", "cloud-init.yaml"),
        "utf-8",
    );
    const userData = rawUserData.replace(/\$\{deploy_ssh_key\}/g, args.sshPublicKey);

    const droplet = new digitalocean.Droplet(resourceName, {
        name: args.name,
        region: args.region,
        size: args.size,
        image: "ubuntu-24-04-x64",
        ipv6: !isDev,
        monitoring: true,
        backups: false,
        sshKeys: [args.sshKeyFingerprint],
        userData: isDev ? undefined : userData,
        tags: [`sugarcane-${args.environment}`],
    }, {
        protect: isDev,
        ignoreChanges: isDev
            ? ["image", "size", "userData", "ipv6", "monitoring", "sshKeys", "backups", "tags", "name", "resize", "vpcUuid"]
            : [],
    });

    const firewall = new digitalocean.Firewall(`${resourceName}-fw`, {
        name: `${args.name}-fw`,
        dropletIds: [droplet.id.apply((id) => parseInt(id, 10))],
        inboundRules: [
            { protocol: "tcp", portRange: "22", sourceAddresses: ["0.0.0.0/0", "::/0"] },
            { protocol: "tcp", portRange: "80", sourceAddresses: ["0.0.0.0/0", "::/0"] },
            { protocol: "tcp", portRange: "443", sourceAddresses: ["0.0.0.0/0", "::/0"] },
        ],
        outboundRules: [
            { protocol: "tcp", portRange: "1-65535", destinationAddresses: ["0.0.0.0/0", "::/0"] },
            { protocol: "udp", portRange: "1-65535", destinationAddresses: ["0.0.0.0/0", "::/0"] },
            { protocol: "icmp", destinationAddresses: ["0.0.0.0/0", "::/0"] },
        ],
    });

    let reservedIp: digitalocean.ReservedIp | undefined;
    let ipv4: pulumi.Output<string> = droplet.ipv4Address;

    if (!isDev) {
        reservedIp = new digitalocean.ReservedIp("prod-reserved-ip", {
            region: args.region,
        });
        new digitalocean.ReservedIpAssignment("prod-reserved-ip-assign", {
            ipAddress: reservedIp.ipAddress,
            dropletId: droplet.id.apply((id) => parseInt(id, 10)),
        });
        ipv4 = reservedIp.ipAddress;
    }

    return {
        droplet,
        firewall,
        reservedIp,
        ipv4,
        id: droplet.id,
    };
}
