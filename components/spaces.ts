import * as pulumi from "@pulumi/pulumi";
import * as digitalocean from "@pulumi/digitalocean";

export interface SpacesArgs {
    environment: "dev" | "prod";
    region: string;
    enabled: boolean;
}

export interface SpacesResult {
    bucket: digitalocean.SpacesBucket | undefined;
    endpoint: pulumi.Output<string> | string;
    bucketName: string;
}

/**
 * Provisions a DigitalOcean Spaces bucket (S3-compatible object storage) for
 * prod uploads. Costs $5/mo for the first 250 GB. Gated behind `enabled` so
 * dev stays on MinIO (free, lives in the droplet).
 *
 * S3 access keys are NOT managed by Pulumi — generate them manually in the
 * DO dashboard under API > Spaces Keys and pass them to the app via .env
 * (S3_ACCESS_KEY / S3_SECRET_KEY). This avoids leaking a long-lived credential
 * into Pulumi state unnecessarily.
 */
export function buildSpaces(args: SpacesArgs): SpacesResult {
    const bucketName = `sugarcane-${args.environment}-uploads`;

    if (!args.enabled) {
        return {
            bucket: undefined,
            endpoint: "",
            bucketName,
        };
    }

    const bucket = new digitalocean.SpacesBucket(`spaces-${args.environment}`, {
        name: bucketName,
        region: args.region,
        acl: "private",
        versioning: { enabled: false },
    });

    const endpoint = pulumi.interpolate`https://${args.region}.digitaloceanspaces.com`;

    return {
        bucket,
        endpoint,
        bucketName,
    };
}
