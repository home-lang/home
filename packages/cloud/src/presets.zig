// Infrastructure Presets - Pre-configured CloudFormation templates
// Based on ts-cloud preset patterns for common infrastructure configurations

const std = @import("std");
const Allocator = std.mem.Allocator;
const cf = @import("cloudformation.zig");
const resources = @import("resources/resources.zig");
const Builder = cf.Builder;
const CfValue = cf.CfValue;
const Fn = cf.Fn;

// ============================================================================
// Preset Configuration Types
// ============================================================================

/// Common project configuration
pub const ProjectConfig = struct {
    name: []const u8,
    slug: []const u8,
    region: []const u8 = "us-east-1",
    environment: []const u8 = "production",
    domain: ?[]const u8 = null,
};

/// Static website preset options
pub const StaticSiteOptions = struct {
    project: ProjectConfig,
    index_document: []const u8 = "index.html",
    error_document: []const u8 = "error.html",
    enable_cdn: bool = true,
    custom_domain: ?[]const u8 = null,
    certificate_arn: ?[]const u8 = null,
};

/// Serverless API preset options
pub const ServerlessApiOptions = struct {
    project: ProjectConfig,
    runtime: resources.LambdaOptions.Runtime = .nodejs20_x,
    memory_size: u32 = 256,
    timeout: u32 = 30,
    enable_cors: bool = true,
    cors_origins: []const []const u8 = &[_][]const u8{"*"},
    dynamodb_tables: []const TableConfig = &[_]TableConfig{},
    environment_variables: []const EnvVar = &[_]EnvVar{},

    pub const TableConfig = struct {
        name: []const u8,
        partition_key: []const u8,
        sort_key: ?[]const u8 = null,
    };

    pub const EnvVar = struct {
        key: []const u8,
        value: []const u8,
    };
};

/// Full-stack app preset options (ECS + RDS + S3 + CloudFront)
pub const FullStackOptions = struct {
    project: ProjectConfig,
    container_image: []const u8,
    container_port: u16 = 3000,
    cpu: resources.FargateTaskOptions.Cpu = .@"256",
    memory: resources.FargateTaskOptions.Memory = .@"512",
    desired_count: u32 = 2,
    database_engine: resources.RdsOptions.Engine = .postgres,
    database_instance_class: resources.RdsOptions.InstanceClass = .db_t3_micro,
    enable_cdn: bool = true,
    static_bucket: bool = true,
    vpc_cidr: []const u8 = "10.0.0.0/16",
    certificate_arn: ?[]const u8 = null,
};

/// Microservices preset options
pub const MicroservicesOptions = struct {
    project: ProjectConfig,
    services: []const ServiceConfig = &[_]ServiceConfig{},
    shared_vpc: bool = true,
    enable_service_discovery: bool = true,

    pub const ServiceConfig = struct {
        name: []const u8,
        image: []const u8,
        port: u16 = 80,
        cpu: resources.FargateTaskOptions.Cpu = .@"256",
        memory: resources.FargateTaskOptions.Memory = .@"512",
        desired_count: u32 = 2,
        health_check_path: []const u8 = "/health",
    };
};

// ============================================================================
// Presets
// ============================================================================

pub const Presets = struct {
    /// Create a static website infrastructure
    /// Includes: S3 bucket, CloudFront distribution (optional), Route53 (optional)
    pub fn createStaticSite(allocator: Allocator, options: StaticSiteOptions) !*Builder {
        var builder = try allocator.create(Builder);
        builder.* = Builder.init(allocator, options.project.slug, options.project.environment);
        errdefer {
            builder.deinit();
            allocator.destroy(builder);
        }

        _ = builder.withDescription("Static website infrastructure");

        try builder.addEnvironmentParameter();
        try builder.addProductionCondition();

        const template = builder.getTemplate();

        // S3 Bucket for website content
        const bucket_id = try builder.ownedLogicalId("WebsiteBucket");
        const bucket_result = try resources.Storage.createBucket(allocator, .{
            .website = true,
            .website_index = options.index_document,
            .website_error = options.error_document,
            .public = false, // Policy attached explicitly below with exact bucket_id
            .cors_enabled = true,
            .block_public_access = options.enable_cdn,
        });
        try template.addResource(bucket_id, bucket_result.bucket);

        // Public bucket policy when not fronted by CloudFront OAI
        if (!options.enable_cdn) {
            const policy_id = try builder.ownedLogicalId("WebsiteBucketPolicy");
            const policy = try resources.Storage.createPublicBucketPolicyForRef(allocator, bucket_id);
            try template.addResource(policy_id, policy);
        }

        // CloudFront distribution
        if (options.enable_cdn) {
            // Origin Access Identity
            const oai_id = try builder.ownedLogicalId("CloudFrontOAI");
            var oai_props = std.StringHashMap(CfValue).init(allocator);
            var oai_config = std.StringHashMap(CfValue).init(allocator);
            try oai_config.put("Comment", CfValue.str("OAI for static website"));
            try oai_props.put("CloudFrontOriginAccessIdentityConfig", .{ .object = oai_config });
            try template.addResource(oai_id, .{
                .type = "AWS::CloudFront::CloudFrontOriginAccessIdentity",
                .properties = oai_props,
            });

            // Grant CloudFront OAI read access to the private S3 bucket (prevents 403)
            const oai_policy_id = try builder.ownedLogicalId("WebsiteBucketPolicy");
            const oai_policy = try resources.Storage.createOaiBucketPolicy(allocator, bucket_id, oai_id);
            try template.addResource(oai_policy_id, oai_policy);

            // CloudFront distribution
            const dist_id = try builder.ownedLogicalId("CloudFrontDistribution");
            var dist_props = std.StringHashMap(CfValue).init(allocator);
            var dist_config = std.StringHashMap(CfValue).init(allocator);

            try dist_config.put("Enabled", CfValue.fromBool(true));
            try dist_config.put("DefaultRootObject", CfValue.str(options.index_document));
            try dist_config.put("HttpVersion", CfValue.str("http2"));
            try dist_config.put("PriceClass", CfValue.str("PriceClass_100"));

            // Origins
            var origin = std.StringHashMap(CfValue).init(allocator);
            try origin.put("Id", CfValue.str("S3Origin"));
            try origin.put("DomainName", Fn.getAtt(bucket_id, "RegionalDomainName"));

            var s3_config = std.StringHashMap(CfValue).init(allocator);
            const oai_sub = try std.fmt.allocPrint(allocator, "origin-access-identity/cloudfront/${{{s}}}", .{oai_id});
            errdefer allocator.free(oai_sub);
            try s3_config.put("OriginAccessIdentity", .{ .sub = cf.Sub.initOwned(oai_sub) });
            try origin.put("S3OriginConfig", .{ .object = s3_config });

            const origins = try allocator.alloc(CfValue, 1);
            origins[0] = .{ .object = origin };
            try dist_config.put("Origins", .{ .array = origins });

            // Default cache behavior
            var cache_behavior = std.StringHashMap(CfValue).init(allocator);
            try cache_behavior.put("TargetOriginId", CfValue.str("S3Origin"));
            try cache_behavior.put("ViewerProtocolPolicy", CfValue.str("redirect-to-https"));
            try cache_behavior.put("CachePolicyId", CfValue.str("658327ea-f89d-4fab-a63d-7e88639e58f6")); // CachingOptimized

            const allowed_methods = try allocator.alloc(CfValue, 2);
            allowed_methods[0] = CfValue.str("GET");
            allowed_methods[1] = CfValue.str("HEAD");
            try cache_behavior.put("AllowedMethods", .{ .array = allowed_methods });

            try dist_config.put("DefaultCacheBehavior", .{ .object = cache_behavior });

            // Custom domain
            if (options.custom_domain) |domain| {
                const aliases = try allocator.alloc(CfValue, 1);
                aliases[0] = CfValue.str(domain);
                try dist_config.put("Aliases", .{ .array = aliases });

                if (options.certificate_arn) |cert_arn| {
                    var viewer_cert = std.StringHashMap(CfValue).init(allocator);
                    try viewer_cert.put("AcmCertificateArn", CfValue.str(cert_arn));
                    try viewer_cert.put("SslSupportMethod", CfValue.str("sni-only"));
                    try viewer_cert.put("MinimumProtocolVersion", CfValue.str("TLSv1.2_2021"));
                    try dist_config.put("ViewerCertificate", .{ .object = viewer_cert });
                }
            }

            try dist_props.put("DistributionConfig", .{ .object = dist_config });
            try template.addResource(dist_id, .{
                .type = "AWS::CloudFront::Distribution",
                .properties = dist_props,
            });

            // Outputs
            try template.addOutput("CloudFrontDomainName", .{
                .description = "CloudFront distribution domain name",
                .value = Fn.getAtt(dist_id, "DomainName"),
            });
            try template.addOutput("CloudFrontDistributionId", .{
                .description = "CloudFront distribution ID",
                .value = Fn.ref(dist_id),
            });
        }

        // Outputs
        try template.addOutput("WebsiteBucketName", .{
            .description = "S3 bucket name for website content",
            .value = Fn.ref(bucket_id),
        });

        if (!options.enable_cdn) {
            try template.addOutput("WebsiteURL", .{
                .description = "Website URL",
                .value = Fn.getAtt(bucket_id, "WebsiteURL"),
            });
        }

        return builder;
    }

    /// Create a serverless API infrastructure
    /// Includes: Lambda function, API Gateway, DynamoDB tables (optional)
    pub fn createServerlessApi(allocator: Allocator, options: ServerlessApiOptions) !*Builder {
        var builder = try allocator.create(Builder);
        builder.* = Builder.init(allocator, options.project.slug, options.project.environment);
        errdefer {
            builder.deinit();
            allocator.destroy(builder);
        }

        _ = builder.withDescription("Serverless API infrastructure");

        try builder.addEnvironmentParameter();
        try builder.addProductionCondition();

        const template = builder.getTemplate();

        // Lambda execution role
        const role_id = try builder.ownedLogicalId("LambdaExecutionRole");
        var role_props = std.StringHashMap(CfValue).init(allocator);
        try role_props.put("RoleName", .{ .sub = cf.Sub.init("${AWS::StackName}-lambda-role") });

        var assume_role_policy = std.StringHashMap(CfValue).init(allocator);
        try assume_role_policy.put("Version", CfValue.str("2012-10-17"));

        var statement = std.StringHashMap(CfValue).init(allocator);
        try statement.put("Effect", CfValue.str("Allow"));

        var principal = std.StringHashMap(CfValue).init(allocator);
        try principal.put("Service", CfValue.str("lambda.amazonaws.com"));
        try statement.put("Principal", .{ .object = principal });
        try statement.put("Action", CfValue.str("sts:AssumeRole"));

        const statements = try allocator.alloc(CfValue, 1);
        statements[0] = .{ .object = statement };
        try assume_role_policy.put("Statement", .{ .array = statements });

        try role_props.put("AssumeRolePolicyDocument", .{ .object = assume_role_policy });

        // Managed policies
        const policies = try allocator.alloc(CfValue, 1);
        policies[0] = CfValue.str("arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole");
        try role_props.put("ManagedPolicyArns", .{ .array = policies });

        try template.addResource(role_id, .{
            .type = "AWS::IAM::Role",
            .properties = role_props,
        });

        // DynamoDB tables
        for (options.dynamodb_tables) |table_config| {
            const table_id = try builder.ownedLogicalId(table_config.name);
            const sort_key: ?resources.DynamoDbOptions.KeyAttribute = if (table_config.sort_key) |sk|
                .{ .name = sk, .type = .S }
            else
                null;

            const table = try resources.Database.createDynamoDbTable(allocator, .{
                .table_name = try builder.ownedResourceName(table_config.name),
                .partition_key = .{ .name = table_config.partition_key, .type = .S },
                .sort_key = sort_key,
            });
            try template.addResource(table_id, table);

            try template.addOutput(try builder.ownedFmt("{s}TableName", .{table_config.name}), .{
                .description = try builder.ownedFmt("{s} DynamoDB table name", .{table_config.name}),
                .value = Fn.ref(table_id),
            });
        }

        // Lambda function
        const lambda_id = try builder.ownedLogicalId("ApiFunction");

        // Build environment variables
        var env_vars = std.ArrayList(resources.LambdaOptions.EnvVar).empty;
        defer env_vars.deinit(allocator);

        for (options.environment_variables) |env| {
            try env_vars.append(allocator, .{ .key = env.key, .value = env.value });
        }
        try env_vars.append(allocator, .{ .key = "ENVIRONMENT", .value = options.project.environment });

        const lambda = try resources.Compute.createLambda(allocator, .{
            .function_name = try builder.ownedResourceName("api"),
            .runtime = options.runtime,
            .handler = "index.handler",
            .memory_size = options.memory_size,
            .timeout = options.timeout,
            .role_ref = role_id,
            .environment = env_vars.items,
            .code_zip_file = "exports.handler = async (event) => { return { statusCode: 200, body: 'Hello from Lambda!' }; };",
        });
        try template.addResource(lambda_id, lambda);

        // HTTP API
        const api_id = try builder.ownedLogicalId("HttpApi");
        const cors_config: ?resources.HttpApiOptions.CorsConfig = if (options.enable_cors) .{
            .allow_origins = options.cors_origins,
            .allow_methods = &[_][]const u8{ "GET", "POST", "PUT", "DELETE", "OPTIONS" },
            .allow_headers = &[_][]const u8{ "Content-Type", "Authorization" },
        } else null;

        const http_api = try resources.Network.createHttpApi(allocator, .{
            .name = try builder.ownedResourceName("api"),
            .description = "HTTP API for serverless backend",
            .cors_configuration = cors_config,
        });
        try template.addResource(api_id, http_api);

        // Lambda permission for API Gateway
        const permission_id = try builder.ownedLogicalId("LambdaApiPermission");
        var perm_props = std.StringHashMap(CfValue).init(allocator);
        try perm_props.put("FunctionName", Fn.ref(lambda_id));
        try perm_props.put("Action", CfValue.str("lambda:InvokeFunction"));
        try perm_props.put("Principal", CfValue.str("apigateway.amazonaws.com"));
        const source_arn = try std.fmt.allocPrint(allocator, "arn:aws:execute-api:${{AWS::Region}}:${{AWS::AccountId}}:${{{s}}}/*", .{api_id});
        errdefer allocator.free(source_arn);
        try perm_props.put("SourceArn", .{ .sub = cf.Sub.initOwned(source_arn) });

        try template.addResource(permission_id, .{
            .type = "AWS::Lambda::Permission",
            .properties = perm_props,
        });

        // API integration
        const integration_id = try builder.ownedLogicalId("ApiIntegration");
        var int_props = std.StringHashMap(CfValue).init(allocator);
        try int_props.put("ApiId", Fn.ref(api_id));
        try int_props.put("IntegrationType", CfValue.str("AWS_PROXY"));
        try int_props.put("IntegrationUri", Fn.getAtt(lambda_id, "Arn"));
        try int_props.put("PayloadFormatVersion", CfValue.str("2.0"));

        try template.addResource(integration_id, .{
            .type = "AWS::ApiGatewayV2::Integration",
            .properties = int_props,
        });

        // Default route
        const route_id = try builder.ownedLogicalId("DefaultRoute");
        var route_props = std.StringHashMap(CfValue).init(allocator);
        try route_props.put("ApiId", Fn.ref(api_id));
        try route_props.put("RouteKey", CfValue.str("$default"));
        const target_sub = try std.fmt.allocPrint(allocator, "integrations/${{{s}}}", .{integration_id});
        errdefer allocator.free(target_sub);
        try route_props.put("Target", .{ .sub = cf.Sub.initOwned(target_sub) });

        try template.addResource(route_id, .{
            .type = "AWS::ApiGatewayV2::Route",
            .properties = route_props,
        });

        // Stage
        const stage_id = try builder.ownedLogicalId("ApiStage");
        var stage_props = std.StringHashMap(CfValue).init(allocator);
        try stage_props.put("ApiId", Fn.ref(api_id));
        try stage_props.put("StageName", CfValue.str("$default"));
        try stage_props.put("AutoDeploy", CfValue.fromBool(true));

        try template.addResource(stage_id, .{
            .type = "AWS::ApiGatewayV2::Stage",
            .properties = stage_props,
        });

        // Outputs
        try template.addOutput("ApiEndpoint", .{
            .description = "HTTP API endpoint URL",
            .value = Fn.getAtt(api_id, "ApiEndpoint"),
        });

        try template.addOutput("LambdaFunctionArn", .{
            .description = "Lambda function ARN",
            .value = Fn.getAtt(lambda_id, "Arn"),
        });

        return builder;
    }

    /// Create a full-stack application infrastructure
    /// Includes: VPC, ECS Fargate, RDS, S3, CloudFront, ALB
    pub fn createFullStackApp(allocator: Allocator, options: FullStackOptions) !*Builder {
        var builder = try allocator.create(Builder);
        builder.* = Builder.init(allocator, options.project.slug, options.project.environment);
        errdefer {
            builder.deinit();
            allocator.destroy(builder);
        }

        _ = builder.withDescription("Full-stack application infrastructure");

        try builder.addEnvironmentParameter();
        try builder.addProductionCondition();

        const template = builder.getTemplate();

        // VPC
        const vpc_id = try builder.ownedLogicalId("VPC");
        const vpc = try resources.Network.createVpc(allocator, .{
            .cidr_block = options.vpc_cidr,
            .tags = &[_]resources.VpcOptions.Tag{
                .{ .key = "Name", .value = try builder.ownedResourceName("vpc") },
            },
        });
        try template.addResource(vpc_id, vpc);

        // Internet Gateway
        const igw_id = try builder.ownedLogicalId("InternetGateway");
        const igw = try resources.Network.createInternetGateway(allocator, &[_]resources.VpcOptions.Tag{
            .{ .key = "Name", .value = try builder.ownedResourceName("igw") },
        });
        try template.addResource(igw_id, igw);

        // Gateway attachment
        const attach_id = try builder.ownedLogicalId("GatewayAttachment");
        const attachment = try resources.Network.createGatewayAttachment(allocator, vpc_id, igw_id);
        try template.addResource(attach_id, attachment);

        // Public subnets (2 AZs)
        const subnet1_id = try builder.ownedLogicalId("PublicSubnet1");
        const subnet1 = try resources.Network.createSubnet(allocator, .{
            .vpc_ref = vpc_id,
            .cidr_block = "10.0.1.0/24",
            .availability_zone = try builder.ownedFmt("{s}a", .{options.project.region}),
            .map_public_ip_on_launch = true,
            .tags = &[_]resources.SubnetOptions.Tag{
                .{ .key = "Name", .value = try builder.ownedResourceName("public-1") },
            },
        });
        try template.addResource(subnet1_id, subnet1);

        const subnet2_id = try builder.ownedLogicalId("PublicSubnet2");
        const subnet2 = try resources.Network.createSubnet(allocator, .{
            .vpc_ref = vpc_id,
            .cidr_block = "10.0.2.0/24",
            .availability_zone = try builder.ownedFmt("{s}b", .{options.project.region}),
            .map_public_ip_on_launch = true,
            .tags = &[_]resources.SubnetOptions.Tag{
                .{ .key = "Name", .value = try builder.ownedResourceName("public-2") },
            },
        });
        try template.addResource(subnet2_id, subnet2);

        // Private subnets for database
        const db_subnet1_id = try builder.ownedLogicalId("PrivateSubnet1");
        const db_subnet1 = try resources.Network.createSubnet(allocator, .{
            .vpc_ref = vpc_id,
            .cidr_block = "10.0.10.0/24",
            .availability_zone = try builder.ownedFmt("{s}a", .{options.project.region}),
            .tags = &[_]resources.SubnetOptions.Tag{
                .{ .key = "Name", .value = try builder.ownedResourceName("private-1") },
            },
        });
        try template.addResource(db_subnet1_id, db_subnet1);

        const db_subnet2_id = try builder.ownedLogicalId("PrivateSubnet2");
        const db_subnet2 = try resources.Network.createSubnet(allocator, .{
            .vpc_ref = vpc_id,
            .cidr_block = "10.0.11.0/24",
            .availability_zone = try builder.ownedFmt("{s}b", .{options.project.region}),
            .tags = &[_]resources.SubnetOptions.Tag{
                .{ .key = "Name", .value = try builder.ownedResourceName("private-2") },
            },
        });
        try template.addResource(db_subnet2_id, db_subnet2);

        // Route table
        const rt_id = try builder.ownedLogicalId("PublicRouteTable");
        const route_table = try resources.Network.createRouteTable(allocator, vpc_id, &[_]resources.VpcOptions.Tag{
            .{ .key = "Name", .value = try builder.ownedResourceName("public-rt") },
        });
        try template.addResource(rt_id, route_table);

        // Default route to internet
        const route_id = try builder.ownedLogicalId("DefaultRoute");
        const route = try resources.Network.createRoute(allocator, rt_id, "0.0.0.0/0", igw_id);
        var route_resource = route;
        route_resource.depends_on = try builder.ownedDependsOn(&[_][]const u8{attach_id});
        try template.addResource(route_id, route_resource);

        // Route table associations
        const assoc1_id = try builder.ownedLogicalId("SubnetRouteTableAssociation1");
        const assoc1 = try resources.Network.createSubnetRouteTableAssociation(allocator, subnet1_id, rt_id);
        try template.addResource(assoc1_id, assoc1);

        const assoc2_id = try builder.ownedLogicalId("SubnetRouteTableAssociation2");
        const assoc2 = try resources.Network.createSubnetRouteTableAssociation(allocator, subnet2_id, rt_id);
        try template.addResource(assoc2_id, assoc2);

        // Security Groups
        const alb_sg_id = try builder.ownedLogicalId("ALBSecurityGroup");
        const alb_sg = try resources.Network.createWebServerSecurityGroup(allocator, vpc_id, try builder.ownedResourceName("alb-sg"));
        try template.addResource(alb_sg_id, alb_sg);

        const app_sg_id = try builder.ownedLogicalId("AppSecurityGroup");
        const app_sg = try resources.Network.createSecurityGroup(allocator, .{
            .group_name = try builder.ownedResourceName("app-sg"),
            .group_description = "Security group for ECS tasks",
            .vpc_ref = vpc_id,
            .ingress_rules = &[_]resources.SecurityGroupOptions.IngressRule{
                .{ .from_port = options.container_port, .to_port = options.container_port, .source_security_group_ref = alb_sg_id, .description = "From ALB" },
            },
        });
        try template.addResource(app_sg_id, app_sg);

        const db_sg_id = try builder.ownedLogicalId("DatabaseSecurityGroup");
        const db_port = options.database_engine.defaultPort();
        const db_sg = try resources.Network.createSecurityGroup(allocator, .{
            .group_name = try builder.ownedResourceName("db-sg"),
            .group_description = "Security group for RDS",
            .vpc_ref = vpc_id,
            .ingress_rules = &[_]resources.SecurityGroupOptions.IngressRule{
                .{ .from_port = db_port, .to_port = db_port, .source_security_group_ref = app_sg_id, .description = "From App" },
            },
        });
        try template.addResource(db_sg_id, db_sg);

        // DB Subnet Group
        const db_subnet_group_id = try builder.ownedLogicalId("DBSubnetGroup");
        const db_subnet_group = try resources.Database.createSubnetGroup(allocator, .{
            .db_subnet_group_name = try builder.ownedResourceName("db-subnet-group"),
            .db_subnet_group_description = "Database subnet group",
            .subnet_refs = &[_][]const u8{ db_subnet1_id, db_subnet2_id },
        });
        try template.addResource(db_subnet_group_id, db_subnet_group);

        // Database master password parameter (NoEcho — never hardcode plaintext passwords)
        try template.addParameter("DatabaseMasterPassword", .{
            .type = .String,
            .description = "Master password for the RDS database instance (supply via Secrets Manager or parameter override)",
            .no_echo = true,
            .min_length = 16,
        });

        // RDS Instance (master password wired via Fn::Ref to the NoEcho DatabaseMasterPassword parameter)
        const rds_id = try builder.ownedLogicalId("Database");
        const rds = try resources.Database.createRdsInstance(allocator, .{
            .db_instance_identifier = try builder.ownedResourceName("db"),
            .engine = options.database_engine,
            .instance_class = options.database_instance_class,
            .master_username = "admin",
            .master_password_ref = "DatabaseMasterPassword",
            .db_subnet_group_ref = db_subnet_group_id,
            .vpc_security_group_refs = &[_][]const u8{db_sg_id},
            .multi_az = std.mem.eql(u8, options.project.environment, "production"),
        });
        try template.addResource(rds_id, rds);

        // ECS Cluster
        const cluster_id = try builder.ownedLogicalId("ECSCluster");
        const cluster = try resources.Compute.createEcsCluster(allocator, try builder.ownedResourceName("cluster"));
        try template.addResource(cluster_id, cluster);

        // Task execution role
        const exec_role_id = try builder.ownedLogicalId("TaskExecutionRole");
        var exec_role_props = std.StringHashMap(CfValue).init(allocator);
        try exec_role_props.put("RoleName", .{ .sub = cf.Sub.init("${AWS::StackName}-task-execution-role") });

        var assume_policy = std.StringHashMap(CfValue).init(allocator);
        try assume_policy.put("Version", CfValue.str("2012-10-17"));
        var stmt = std.StringHashMap(CfValue).init(allocator);
        try stmt.put("Effect", CfValue.str("Allow"));
        var principal = std.StringHashMap(CfValue).init(allocator);
        try principal.put("Service", CfValue.str("ecs-tasks.amazonaws.com"));
        try stmt.put("Principal", .{ .object = principal });
        try stmt.put("Action", CfValue.str("sts:AssumeRole"));
        const stmts = try allocator.alloc(CfValue, 1);
        stmts[0] = .{ .object = stmt };
        try assume_policy.put("Statement", .{ .array = stmts });
        try exec_role_props.put("AssumeRolePolicyDocument", .{ .object = assume_policy });

        const managed_policies = try allocator.alloc(CfValue, 1);
        managed_policies[0] = CfValue.str("arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy");
        try exec_role_props.put("ManagedPolicyArns", .{ .array = managed_policies });

        try template.addResource(exec_role_id, .{
            .type = "AWS::IAM::Role",
            .properties = exec_role_props,
        });

        // Task Definition
        const task_id = try builder.ownedLogicalId("TaskDefinition");
        const task = try resources.Compute.createFargateTask(allocator, .{
            .family = try builder.ownedResourceName("task"),
            .cpu = options.cpu,
            .memory = options.memory,
            .execution_role_ref = exec_role_id,
            .containers = &[_]resources.FargateTaskOptions.ContainerDef{
                .{
                    .name = "app",
                    .image = options.container_image,
                    .port_mappings = &[_]resources.FargateTaskOptions.PortMapping{
                        .{ .container_port = options.container_port },
                    },
                    .log_configuration = .{
                        .log_driver = "awslogs",
                        .options = &[_]resources.FargateTaskOptions.LogConfig.LogOption{
                            .{ .name = "awslogs-group", .value = try builder.ownedFmt("/ecs/{s}", .{options.project.slug}) },
                            .{ .name = "awslogs-region", .value = options.project.region },
                            .{ .name = "awslogs-stream-prefix", .value = "ecs" },
                        },
                    },
                },
            },
        });
        try template.addResource(task_id, task);

        // ALB
        const alb_id = try builder.ownedLogicalId("ApplicationLoadBalancer");
        const alb = try resources.Network.createAlb(allocator, .{
            .name = try builder.ownedResourceName("alb"),
            .subnet_refs = &[_][]const u8{ subnet1_id, subnet2_id },
            .security_group_refs = &[_][]const u8{alb_sg_id},
        });
        try template.addResource(alb_id, alb);

        // Target Group
        const tg_id = try builder.ownedLogicalId("TargetGroup");
        const target_group = try resources.Network.createTargetGroup(allocator, .{
            .name = try builder.ownedResourceName("tg"),
            .port = options.container_port,
            .vpc_ref = vpc_id,
            .target_type = .ip,
            .health_check = .{
                .path = "/health",
                .interval = 30,
            },
        });
        try template.addResource(tg_id, target_group);

        // ACM Certificate parameter when not explicitly supplied (HTTPS 443 listener requires a cert)
        if (options.certificate_arn == null) {
            try template.addParameter("AcmCertificateArn", .{
                .type = .String,
                .description = "ARN of the ACM TLS certificate for the HTTPS ALB listener",
                .min_length = 20,
            });
        }

        // Listener (HTTPS on port 443 with TLS 1.3 policy and ACM certificate)
        const listener_id = try builder.ownedLogicalId("Listener");
        const cert_entry: resources.ListenerOptions.Certificate = if (options.certificate_arn) |arn|
            .{ .certificate_arn = arn }
        else
            .{ .certificate_ref = "AcmCertificateArn" };
        const listener = try resources.Network.createListener(allocator, .{
            .load_balancer_ref = alb_id,
            .port = 443,
            .protocol = .HTTPS,
            .ssl_policy = "ELBSecurityPolicy-TLS13-1-2-2021-06",
            .certificates = &[_]resources.ListenerOptions.Certificate{cert_entry},
            .default_target_group_ref = tg_id,
        });
        try template.addResource(listener_id, listener);

        // ECS Service (tasks use Fn::Ref for subnets/security groups and assign public IP for IGW-backed public subnets)
        const service_id = try builder.ownedLogicalId("ECSService");
        var service = try resources.Compute.createEcsService(allocator, .{
            .service_name = try builder.ownedResourceName("service"),
            .cluster_ref = cluster_id,
            .task_definition_ref = task_id,
            .desired_count = options.desired_count,
            .network_configuration = .{
                .subnet_refs = &[_][]const u8{ subnet1_id, subnet2_id },
                .security_group_refs = &[_][]const u8{app_sg_id},
                .assign_public_ip = true,
            },
            .load_balancers = &[_]resources.EcsServiceOptions.LoadBalancerConfig{
                .{ .container_name = "app", .container_port = options.container_port, .target_group_ref = tg_id },
            },
            .health_check_grace_period = 60,
        });
        service.depends_on = try builder.ownedDependsOn(&[_][]const u8{listener_id});
        try template.addResource(service_id, service);

        // CloudWatch Log Group
        const log_group_id = try builder.ownedLogicalId("LogGroup");
        var log_props = std.StringHashMap(CfValue).init(allocator);
        try log_props.put("LogGroupName", CfValue.str(try builder.ownedFmt("/ecs/{s}", .{options.project.slug})));
        try log_props.put("RetentionInDays", CfValue.int(30));
        try template.addResource(log_group_id, .{
            .type = "AWS::Logs::LogGroup",
            .properties = log_props,
        });

        // Static assets bucket
        if (options.static_bucket) {
            const assets_id = try builder.ownedLogicalId("AssetsBucket");
            const assets_result = try resources.Storage.createPrivateBucket(allocator, try builder.ownedResourceName("assets"));
            try template.addResource(assets_id, assets_result.bucket);

            try template.addOutput("AssetsBucketName", .{
                .description = "S3 bucket for static assets",
                .value = Fn.ref(assets_id),
            });
        }

        // Outputs
        try template.addOutput("VpcId", .{
            .description = "VPC ID",
            .value = Fn.ref(vpc_id),
        });

        try template.addOutput("ALBDnsName", .{
            .description = "Application Load Balancer DNS name",
            .value = Fn.getAtt(alb_id, "DNSName"),
        });

        try template.addOutput("DatabaseEndpoint", .{
            .description = "RDS endpoint",
            .value = Fn.getAtt(rds_id, "Endpoint.Address"),
        });

        try template.addOutput("ECSClusterArn", .{
            .description = "ECS Cluster ARN",
            .value = Fn.getAtt(cluster_id, "Arn"),
        });

        return builder;
    }
};

// ============================================================================
// Tests
// ============================================================================

test "create static site preset" {
    const allocator = std.testing.allocator;

    const builder = try Presets.createStaticSite(allocator, .{
        .project = .{
            .name = "My Website",
            .slug = "my-website",
        },
        .enable_cdn = true,
    });
    defer allocator.destroy(builder);
    defer builder.deinit();

    const json = try builder.build();
    defer allocator.free(json);

    try std.testing.expect(json.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, json, "AWS::S3::Bucket") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "AWS::CloudFront::Distribution") != null);
}

test "create serverless api preset" {
    const allocator = std.testing.allocator;

    const builder = try Presets.createServerlessApi(allocator, .{
        .project = .{
            .name = "My API",
            .slug = "my-api",
        },
        .dynamodb_tables = &[_]ServerlessApiOptions.TableConfig{
            .{ .name = "users", .partition_key = "userId" },
        },
    });
    defer allocator.destroy(builder);
    defer builder.deinit();

    const json = try builder.build();
    defer allocator.free(json);

    try std.testing.expect(json.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, json, "AWS::Lambda::Function") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "AWS::ApiGatewayV2::Api") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "AWS::DynamoDB::Table") != null);
}
