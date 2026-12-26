import crypto from 'crypto';
import { Router, Request, Response } from 'express';
import { mongoDb, redisClient, logger } from '../server';

export const searchRouter = Router();

const MAX_QUERY_LEN = 128;
const MAX_PAGE = 1000;
const MAX_LIMIT = 50;
const MAX_CACHED_PAGE = 10;

function escapeRegex(input: string): string {
    return input.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

// GET /api/search - Search for packages
searchRouter.get('/', async (req: Request, res: Response) => {
    try {
        const rawQuery = typeof req.query.q === 'string' ? req.query.q.trim() : '';
        const rawPage = Number.parseInt(String(req.query.page ?? ''), 10);
        const rawLimit = Number.parseInt(String(req.query.limit ?? ''), 10);
        const page = Number.isFinite(rawPage) && rawPage >= 1 ? Math.min(rawPage, MAX_PAGE) : 1;
        const limit = Number.isFinite(rawLimit) && rawLimit >= 1 ? Math.min(rawLimit, MAX_LIMIT) : 20;
        const skip = (page - 1) * limit;

        if (!rawQuery) {
            return res.status(400).json({ error: 'Query parameter "q" is required' });
        }
        if (rawQuery.length > MAX_QUERY_LEN) {
            return res.status(400).json({ error: `Query parameter "q" must be at most ${MAX_QUERY_LEN} characters` });
        }

        const query = rawQuery;
        const escapedQuery = escapeRegex(query);
        const canCache = page <= MAX_CACHED_PAGE;
        const queryHash = crypto.createHash('sha256').update(query.toLowerCase()).digest('hex');
        const cacheKey = `search:${queryHash}:${page}:${limit}`;

        if (canCache) {
            const cached = await redisClient.get(cacheKey);
            if (cached) {
                logger.info('Returning cached search results', { query });
                return res.json(JSON.parse(cached));
            }
        }

        // Build search query with escaped literal regex to prevent ReDoS
        const searchQuery = {
            $or: [
                { name: { $regex: escapedQuery, $options: 'i' } },
                { description: { $regex: escapedQuery, $options: 'i' } },
                { keywords: { $in: [new RegExp(escapedQuery, 'i')] } }
            ]
        };

        const packages = await mongoDb
            .collection('packages')
            .find(searchQuery)
            .sort({ downloadCount: -1 })
            .skip(skip)
            .limit(limit)
            .toArray();

        const total = await mongoDb.collection('packages').countDocuments(searchQuery);

        const result = {
            packages,
            query,
            pagination: {
                page,
                limit,
                total,
                totalPages: Math.ceil(total / limit)
            }
        };

        if (canCache) {
            await redisClient.setEx(cacheKey, 300, JSON.stringify(result));
        }

        res.json(result);
    } catch (error) {
        logger.error('Error searching packages', { error, query: req.query.q });
        res.status(500).json({ error: 'Search failed' });
    }
});

// GET /api/search/suggestions - Get search suggestions
searchRouter.get('/suggestions', async (req: Request, res: Response) => {
    try {
        const rawQuery = typeof req.query.q === 'string' ? req.query.q.trim() : '';
        const rawLimit = Number.parseInt(String(req.query.limit ?? ''), 10);
        const limit = Number.isFinite(rawLimit) && rawLimit >= 1 ? Math.min(rawLimit, 20) : 10;

        if (!rawQuery || rawQuery.length < 2) {
            return res.json({ suggestions: [] });
        }
        if (rawQuery.length > MAX_QUERY_LEN) {
            return res.status(400).json({ error: `Query parameter "q" must be at most ${MAX_QUERY_LEN} characters` });
        }

        const escapedQuery = escapeRegex(rawQuery);
        const packages = await mongoDb
            .collection('packages')
            .find({
                name: { $regex: `^${escapedQuery}`, $options: 'i' }
            })
            .limit(limit)
            .project({ name: 1, description: 1 })
            .toArray();

        res.json({
            suggestions: packages.map(pkg => ({
                name: pkg.name,
                description: pkg.description
            }))
        });
    } catch (error) {
        logger.error('Error getting suggestions', { error, query: req.query.q });
        res.status(500).json({ error: 'Failed to get suggestions' });
    }
});
