import * as pulumi from "@pulumi/pulumi";
import * as digitalocean from "@pulumi/digitalocean";
import { buildDroplet } from "./components/droplet";
import { buildDns } from "./components/dns";
import { buildSpaces } from "./components/spaces";

const sc = new pulumi.Config("sugarcane");

type Environment = "dev" | "prod";

const environment = sc.require("environment") as Environment;
if (environment !== "dev" && environment !== "prod") {
    throw new Error(`sugarcane:environment must be "dev" or "prod", got "${environment}"`);
}

const region = sc.require("region");
const dropletName = sc.require("dropletName");
const dropletSize = sc.require("dropletSize");
const createDroplet = sc.requireBoolean("createDroplet");
const useObjectStorage = sc.getBoolean("useObjectStorage") ?? false;
const domain = sc.get("domain") ?? "";
const sshPublicKey = sc.require("sshPublicKey");

const project = new digitalocean.Project(`sugarcane-${environment}`, {
    name: `sugarcane-${environment}`,
    environment: environment === "prod" ? "Production" : "Staging",
    description: `SugarCane ${environment} resources (managed by Pulumi).`,
    purpose: "Web Application",
});

const sshKey = new digitalocean.SshKey(`sugarcane-${environment}-ssh`, {
    name: `sugarcane-${environment}`,
    publicKey: sshPublicKey,
});

const dropletResult = buildDroplet({
    environment,
    region,
    name: dropletName,
    size: dropletSize,
    sshKeyFingerprint: sshKey.fingerprint,
    sshPublicKey,
    createDroplet,
});

const dnsTargetIp: pulumi.Input<string> | undefined = environment === "dev"
    ? sc.require("existingDropletIp")
    : dropletResult.ipv4;

const dnsResult = buildDns({
    environment,
    domain,
    targetIp: dnsTargetIp ?? "0.0.0.0",
    enabled: domain !== "" && dnsTargetIp !== undefined,
});

const spacesResult = buildSpaces({
    environment,
    region,
    enabled: useObjectStorage,
});

if (dropletResult.droplet !== undefined) {
    new digitalocean.ProjectResources(`sugarcane-${environment}-resources`, {
        project: project.id,
        resources: [dropletResult.droplet.dropletUrn],
    });
}

export const dropletIp: pulumi.Output<string> | string = environment === "dev"
    ? sc.require("existingDropletIp")
    : (dropletResult.ipv4 ?? pulumi.output(""));

export const dropletId: pulumi.Output<string> | string = dropletResult.id ?? "";

export const reservedIp: pulumi.Output<string> | undefined = dropletResult.reservedIp?.ipAddress;

export const spacesEndpoint = spacesResult.endpoint;
export const spacesBucket = spacesResult.bucketName;

export const dnsRecords: string[] = dnsResult.fqdns;
