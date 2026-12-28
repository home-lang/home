import { execFile } from 'child_process';
import crypto from 'crypto';
import { Router, Request, Response } from 'express';
import multer from 'multer';
import fs from 'fs/promises';
import path from 'path';
import { promisify } from 'util';
import { mongoDb, logger, STORAGE_PATH } from '../server';
import { AuthRequest, authMiddleware } from '../middleware/auth';
import { validatePackage } from '../validators/package';

const execFileAsync = promisify(execFile);

export const packageRouter = Router();

// Configure multer with server-generated random filenames (never trust file.originalname)
const storage = multer.diskStorage({
    destination: async (req, file, cb) => {
        const uploadDir = path.join(process.cwd(), 'uploads');
        await fs.mkdir(uploadDir, { recursive: true });
        cb(null, uploadDir);
    },
    filename: (_req, _file, cb) => {
        cb(null, `${Date.now()}-${crypto.randomUUID()}.tgz`);
    }
});

const upload = multer({
    storage,
    limits: {
        fileSize: 50 * 1024 * 1024 // 50MB max
    },
    fileFilter: (req, file, cb) => {
        if (file.mimetype === 'application/gzip' || file.originalname.endsWith('.tgz')) {
            cb(null, true);
        } else {
            cb(new Error('Only .tgz files are allowed'));
        }
    }
});

// GET /api/packages - List all packages
packageRouter.get('/', async (req: Request, res: Response) => {
    try {
        const rawPage = Number.parseInt(String(req.query.page ?? ''), 10);
        const rawLimit = Number.parseInt(String(req.query.limit ?? ''), 10);
        const page = Number.isFinite(rawPage) && rawPage >= 1 ? Math.min(rawPage, 10000) : 1;
        const limit = Number.isFinite(rawLimit) && rawLimit >= 1 ? Math.min(rawLimit, 100) : 20;
        const skip = (page - 1) * limit;

        const packages = await mongoDb
            .collection('packages')
            .find({})
            .sort({ downloadCount: -1, createdAt: -1 })
            .skip(skip)
            .limit(limit)
            .toArray();

        const total = await mongoDb.collection('packages').countDocuments();

        res.json({
            packages,
            pagination: {
                page,
                limit,
                total,
                totalPages: Math.ceil(total / limit)
            }
        });
    } catch (error) {
        logger.error('Error fetching packages', { error });
        res.status(500).json({ error: 'Failed to fetch packages' });
    }
});

// GET /api/packages/:name - Get package by name
packageRouter.get('/:name', async (req: Request, res: Response) => {
    try {
        const { name } = req.params;

        const pkg = await mongoDb.collection('packages').findOne({ name });

        if (!pkg) {
            return res.status(404).json({ error: 'Package not found' });
        }

        res.json(pkg);
    } catch (error) {
        logger.error('Error fetching package', { error, name: req.params.name });
        res.status(500).json({ error: 'Failed to fetch package' });
    }
});

// GET /api/packages/:name/:version - Get specific version
packageRouter.get('/:name/:version', async (req: Request, res: Response) => {
    try {
        const { name, version } = req.params;

        const pkg = await mongoDb.collection('packages').findOne({ name });

        if (!pkg) {
            return res.status(404).json({ error: 'Package not found' });
        }

        const versionData = pkg.versions.find((v: any) => v.version === version);

        if (!versionData) {
            return res.status(404).json({ error: 'Version not found' });
        }

        res.json({
            ...pkg,
            version: versionData
        });
    } catch (error) {
        logger.error('Error fetching package version', {
            error,
            name: req.params.name,
            version: req.params.version
        });
        res.status(500).json({ error: 'Failed to fetch package version' });
    }
});

// POST /api/packages - Publish a new package
packageRouter.post(
    '/',
    authMiddleware,
    upload.single('package'),
    async (req: Request, res: Response) => {
        let stagedFile: string | undefined = req.file?.path;
        let storedFile: string | undefined;
        try {
            if (!req.file) {
                return res.status(400).json({ error: 'No package file provided' });
            }

            // Extract and validate real package metadata from the uploaded tarball
            const metadata = await extractPackageMetadata(req.file.path);
            const validation = validatePackage(metadata);

            if (!validation.valid) {
                return res.status(400).json({
                    error: 'Invalid package',
                    issues: validation.errors
                });
            }

            const authUser = (req as AuthRequest).user?.username;
            if (!authUser) {
                return res.status(401).json({ error: 'Authentication required' });
            }

            // Check if package exists
            const existingPkg = await mongoDb.collection('packages').findOne({
                name: metadata.name
            });

            if (existingPkg) {
                // Enforce package ownership before allowing new version publishes
                const isOwner = existingPkg.publishedBy === authUser ||
                    (Array.isArray(existingPkg.maintainers) && existingPkg.maintainers.includes(authUser));
                if (!isOwner) {
                    return res.status(403).json({
                        error: 'Forbidden: you do not own this package'
                    });
                }

                // Check if version already exists
                const versionExists = existingPkg.versions.some(
                    (v: any) => v.version === metadata.version
                );

                if (versionExists) {
                    return res.status(409).json({
                        error: 'Version already exists'
                    });
                }
            }

            // Move tarball into permanent STORAGE_PATH BEFORE mutating MongoDB
            const tarballFilename = path.basename(req.file.path);
            await fs.mkdir(STORAGE_PATH, { recursive: true });
            const storagePath = path.join(STORAGE_PATH, tarballFilename);
            await fs.rename(req.file.path, storagePath);
            stagedFile = undefined;
            storedFile = storagePath;

            if (existingPkg) {
                await mongoDb.collection('packages').updateOne(
                    { name: metadata.name },
                    {
                        $push: {
                            versions: {
                                version: metadata.version,
                                description: metadata.description,
                                tarball: `/packages/${tarballFilename}`,
                                publishedAt: new Date(),
                                dependencies: metadata.dependencies || {}
                            }
                        },
                        $set: {
                            latestVersion: metadata.version,
                            updatedAt: new Date()
                        }
                    }
                );
            } else {
                await mongoDb.collection('packages').insertOne({
                    name: metadata.name,
                    description: metadata.description,
                    author: metadata.author,
                    license: metadata.license,
                    homepage: metadata.homepage,
                    repository: metadata.repository,
                    keywords: metadata.keywords || [],
                    latestVersion: metadata.version,
                    versions: [
                        {
                            version: metadata.version,
                            description: metadata.description,
                            tarball: `/packages/${tarballFilename}`,
                            publishedAt: new Date(),
                            dependencies: metadata.dependencies || {}
                        }
                    ],
                    downloadCount: 0,
                    createdAt: new Date(),
                    updatedAt: new Date(),
                    publishedBy: authUser
                });
            }

            // Commit succeeded; do not clean up storedFile in finally
            storedFile = undefined;

            logger.info('Package published', {
                name: metadata.name,
                version: metadata.version,
                user: authUser
            });

            res.status(201).json({
                message: 'Package published successfully',
                package: metadata.name,
                version: metadata.version
            });
        } catch (error) {
            if (storedFile) {
                await fs.unlink(storedFile).catch(() => {});
            }
            logger.error('Error publishing package', { error });
            res.status(500).json({ error: 'Failed to publish package' });
        } finally {
            if (stagedFile) {
                await fs.unlink(stagedFile).catch(() => {});
            }
        }
    }
);

// DELETE /api/packages/:name/:version - Unpublish a version
packageRouter.delete(
    '/:name/:version',
    authMiddleware,
    async (req: Request, res: Response) => {
        try {
            const { name, version } = req.params;

            const authUser = (req as AuthRequest).user?.username;
            if (!authUser) {
                return res.status(401).json({ error: 'Authentication required' });
            }

            const pkg = await mongoDb.collection('packages').findOne({ name });

            if (!pkg) {
                return res.status(404).json({ error: 'Package not found' });
            }

            // Enforce package ownership before allowing unpublish
            const isOwner = pkg.publishedBy === authUser ||
                (Array.isArray(pkg.maintainers) && pkg.maintainers.includes(authUser));
            if (!isOwner) {
                return res.status(403).json({
                    error: 'Forbidden: you do not own this package'
                });
            }

            const versions: any[] = Array.isArray(pkg.versions) ? pkg.versions : [];
            const targetVersion = versions.find((v: any) => v.version === version);
            if (!targetVersion) {
                return res.status(404).json({ error: 'Version not found' });
            }

            const remainingVersions = versions.filter((v: any) => v.version !== version);
            const nextLatest = remainingVersions.length > 0
                ? remainingVersions[remainingVersions.length - 1].version
                : null;

            // Remove version and recompute latestVersion atomically
            await mongoDb.collection('packages').updateOne(
                { name },
                {
                    $pull: { versions: { version } },
                    $set: {
                        latestVersion: nextLatest,
                        updatedAt: new Date()
                    }
                }
            );

            // Delete the unpublished tarball from STORAGE_PATH
            if (typeof targetVersion.tarball === 'string') {
                const tarballName = path.basename(targetVersion.tarball);
                if (tarballName && !tarballName.includes('..')) {
                    await fs.unlink(path.join(STORAGE_PATH, tarballName)).catch(() => {});
                }
            }

            logger.info('Package version unpublished', {
                name,
                version,
                user: authUser
            });

            res.json({
                message: 'Version unpublished successfully',
                package: name,
                version
            });
        } catch (error) {
            logger.error('Error unpublishing version', { error });
            res.status(500).json({ error: 'Failed to unpublish version' });
        }
    }
);

// POST /api/packages/:name/download - Track download
packageRouter.post('/:name/download', async (req: Request, res: Response) => {
    try {
        const { name } = req.params;

        await mongoDb.collection('packages').updateOne(
            { name },
            { $inc: { downloadCount: 1 } }
        );

        res.json({ message: 'Download tracked' });
    } catch (error) {
        logger.error('Error tracking download', { error });
        res.status(500).json({ error: 'Failed to track download' });
    }
});

// Extract real package manifest (home.json / package.json) from the uploaded .tgz archive
async function extractPackageMetadata(filePath: string): Promise<any> {
    const { stdout: listOut } = await execFileAsync('tar', ['-tzf', filePath], {
        timeout: 10_000,
        maxBuffer: 2 * 1024 * 1024
    });
    const entries = listOut
        .split('\n')
        .map((line) => line.trim())
        .filter(Boolean);

    // Reject path traversal entries inside the uploaded archive
    for (const entry of entries) {
        if (entry.startsWith('/') || entry.split('/').includes('..')) {
            throw new Error(`Unsafe archive entry path: ${entry}`);
        }
    }

    const manifestEntry = entries.find((entry) =>
        /(?:^|\/)(?:home\.json|package\.json)$/.test(entry)
    );
    if (!manifestEntry) {
        throw new Error('Archive does not contain a home.json or package.json manifest');
    }

    const { stdout: manifestText } = await execFileAsync('tar', ['-xOzf', filePath, manifestEntry], {
        timeout: 10_000,
        maxBuffer: 1024 * 1024
    });
    const parsed = JSON.parse(manifestText);
    if (!parsed || typeof parsed !== 'object') {
        throw new Error('Invalid JSON manifest in archive');
    }
    return parsed;
}
