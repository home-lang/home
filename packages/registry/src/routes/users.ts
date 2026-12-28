import bcrypt from 'bcrypt';
import { Request, Response, Router } from 'express';
import jwt from 'jsonwebtoken';
import { ObjectId } from 'mongodb';
import { authMiddleware, JWT_SECRET } from '../middleware/auth';
import { logger, mongoDb } from '../server';

export const userRouter = Router();

// POST /api/users/register - Register a new user
userRouter.post('/register', async (req: Request, res: Response) => {
    try {
        const { username, email, password } = req.body ?? {};

        if (
            typeof username !== 'string' ||
            typeof email !== 'string' ||
            typeof password !== 'string' ||
            !username.trim() ||
            !email.trim() ||
            !password
        ) {
            return res.status(400).json({
                error: 'Username, email, and password must be non-empty strings'
            });
        }

        // Reserve route-colliding usernames such as "me" (/api/users/me)
        const normalizedUsername = username.trim();
        if (normalizedUsername.toLowerCase() === 'me' || !/^[a-zA-Z0-9_-]{2,39}$/.test(normalizedUsername)) {
            return res.status(400).json({
                error: 'Invalid or reserved username'
            });
        }

        // Check if user already exists (explicit string primitives prevent NoSQL operator injection)
        const existingUser = await mongoDb.collection('users').findOne({
            $or: [{ email: String(email) }, { username: String(username) }]
        });

        if (existingUser) {
            return res.status(409).json({
                error: 'User already exists'
            });
        }

        // Hash password
        const hashedPassword = await bcrypt.hash(password, 10);

        // Create user
        const result = await mongoDb.collection('users').insertOne({
            username,
            email,
            password: hashedPassword,
            createdAt: new Date(),
            packages: []
        });

        logger.info('User registered', { username, email });

        res.status(201).json({
            message: 'User registered successfully',
            userId: result.insertedId
        });
    } catch (error) {
        logger.error('Error registering user', { error });
        res.status(500).json({ error: 'Failed to register user' });
    }
});

// POST /api/users/login - Login
userRouter.post('/login', async (req: Request, res: Response) => {
    try {
        const { email, password } = req.body ?? {};

        if (typeof email !== 'string' || typeof password !== 'string' || !email.trim() || !password) {
            return res.status(400).json({
                error: 'Email and password must be non-empty strings'
            });
        }

        // Find user (explicit string primitive prevents MongoDB {$ne: null} operator injection)
        const user = await mongoDb.collection('users').findOne({ email: String(email) });

        if (!user) {
            return res.status(401).json({ error: 'Invalid credentials' });
        }

        // Verify password
        const validPassword = await bcrypt.compare(password, user.password);

        if (!validPassword) {
            return res.status(401).json({ error: 'Invalid credentials' });
        }

        // Generate token with pinned HS256 algorithm
        const token = jwt.sign(
            { userId: user._id, username: user.username },
            JWT_SECRET,
            { expiresIn: '7d', algorithm: 'HS256' }
        );

        logger.info('User logged in', { username: user.username });

        res.json({
            token,
            user: {
                id: user._id,
                username: user.username,
                email: user.email
            }
        });
    } catch (error) {
        logger.error('Error logging in', { error });
        res.status(500).json({ error: 'Login failed' });
    }
});

// GET /api/users/me - Get current user
userRouter.get('/me', authMiddleware, async (req: Request, res: Response) => {
    try {
        const userId = (req as Request & { user?: { userId: string } }).user?.userId;
        if (!userId || !ObjectId.isValid(userId)) {
            return res.status(401).json({ error: 'Invalid user' });
        }

        const user = await mongoDb.collection('users').findOne(
            { _id: new ObjectId(userId) },
            { projection: { password: 0 } }
        );

        if (!user) {
            return res.status(404).json({ error: 'User not found' });
        }

        res.json(user);
    } catch (error) {
        logger.error('Error fetching user', { error });
        res.status(500).json({ error: 'Failed to fetch user' });
    }
});

// GET /api/users/:username - Get user profile
userRouter.get('/:username', async (req: Request, res: Response) => {
    try {
        const { username } = req.params;

        const user = await mongoDb.collection('users').findOne(
            { username },
            { projection: { password: 0, email: 0 } }
        );

        if (!user) {
            return res.status(404).json({ error: 'User not found' });
        }

        // Get user's packages
        const packages = await mongoDb
            .collection('packages')
            .find({ publishedBy: username })
            .project({ name: 1, description: 1, latestVersion: 1, downloadCount: 1 })
            .toArray();

        res.json({
            ...user,
            packages
        });
    } catch (error) {
        logger.error('Error fetching user profile', { error, username: req.params.username });
        res.status(500).json({ error: 'Failed to fetch user profile' });
    }
});
