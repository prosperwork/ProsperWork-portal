import { z } from "zod";

export type ReviewStatus = "pending" | "approved" | "rejected";
export type ReviewSource = "website" | "portal" | "admin";

export const REVIEW_VIDEO_BUCKET = "pw-review-videos";
export const MAX_REVIEW_VIDEO_BYTES = 50 * 1024 * 1024; // 50 MB
export const ALLOWED_REVIEW_VIDEO_TYPES = [
  "video/mp4",
  "video/webm",
  "video/quicktime",
] as const;

export interface WebsiteReviewRecord {
  id: string;
  reviewer_name: string;
  reviewer_role: string;
  instrument: string | null;
  location: string | null;
  rating: number;
  title: string | null;
  comment: string;
  video_path: string | null;
  video_mime_type: string | null;
  video_size_bytes: number | null;
  video_url?: string | null;
  status: ReviewStatus;
  is_featured: boolean;
  is_verified: boolean;
  source: ReviewSource;
  submitted_by_user_id: string | null;
  reviewed_by: string | null;
  reviewed_at: string | null;
  created_at: string;
  updated_at: string;
}

export interface PublicWebsiteReview {
  id: string;
  reviewer_name: string;
  reviewer_role: string;
  instrument: string | null;
  location: string | null;
  rating: number;
  title: string | null;
  comment: string;
  video_url: string | null;
  video_mime_type: string | null;
  is_featured: boolean;
  is_verified: boolean;
  created_at: string;
}

export interface ReviewStats {
  averageRating: number;
  totalCount: number;
  distribution: Record<1 | 2 | 3 | 4 | 5, number>;
}

export const REVIEWER_ROLES = [
  "Parent",
  "Student",
  "Adult Learner",
  "Guardian",
  "Music Enthusiast",
] as const;

export const REVIEW_MANAGER_ROLES = new Set([
  "super_admin",
  "owner",
  "general_manager",
  "head_admin",
  "admin",
  "sales_marketing",
  "social_media",
]);

const optionalTrimmed = (max: number) =>
  z
    .string()
    .trim()
    .max(max)
    .optional()
    .nullable()
    .transform((v) => (v && v.length > 0 ? v : null));

const optionalVideoPath = z
  .string()
  .trim()
  .max(240)
  .regex(/^reviews\/[0-9]{4}-[0-9]{2}\/[a-zA-Z0-9._-]+$/, "Invalid video reference.")
  .optional()
  .nullable()
  .transform((v) => (v && v.length > 0 ? v : null));

const optionalVideoMime = z
  .enum(ALLOWED_REVIEW_VIDEO_TYPES)
  .optional()
  .nullable()
  .transform((v) => v ?? null);

const optionalVideoSize = z.coerce
  .number()
  .int()
  .min(1)
  .max(MAX_REVIEW_VIDEO_BYTES)
  .optional()
  .nullable()
  .transform((v) => (v && Number.isFinite(v) ? v : null));

const baseReviewObjectSchema = z.object({
  reviewer_name: z
    .string()
    .trim()
    .min(2, "Please enter your name (at least 2 characters).")
    .max(80, "Name must be 80 characters or fewer."),
  reviewer_role: z.string().trim().min(2).max(40).default("Parent"),
  instrument: optionalTrimmed(60),
  location: optionalTrimmed(80),
  rating: z.coerce
    .number()
    .int()
    .min(1, "Please select a rating between 1 and 5 stars.")
    .max(5, "Please select a rating between 1 and 5 stars."),
  title: optionalTrimmed(120),
  comment: z
    .string()
    .trim()
    .max(1200, "Review must be 1,200 characters or fewer.")
    .default(""),
  video_path: optionalVideoPath,
  video_mime_type: optionalVideoMime,
  video_size_bytes: optionalVideoSize,
});

function hasCommentOrVideo(data: { comment: string; video_path: string | null }) {
  return Boolean(data.video_path) || data.comment.trim().length >= 10;
}

const CONTENT_REQUIRED_MSG =
  "Please write at least 10 characters or attach a short video review.";

export const publicReviewSubmitSchema = baseReviewObjectSchema
  .extend({
    website_hp: z.string().optional(),
  })
  .refine(hasCommentOrVideo, {
    message: CONTENT_REQUIRED_MSG,
    path: ["comment"],
  });

export const adminCreateReviewSchema = baseReviewObjectSchema
  .extend({
    status: z.enum(["pending", "approved", "rejected"]).default("approved"),
    is_featured: z.boolean().default(false),
    is_verified: z.boolean().default(true),
  })
  .refine(hasCommentOrVideo, {
    message: CONTENT_REQUIRED_MSG,
    path: ["comment"],
  });

export const adminPatchReviewSchema = z.object({
  id: z.string().uuid("Valid review ID required."),
  status: z.enum(["pending", "approved", "rejected"]).optional(),
  is_featured: z.boolean().optional(),
  is_verified: z.boolean().optional(),
  reviewer_name: z.string().trim().min(2).max(80).optional(),
  reviewer_role: z.string().trim().min(2).max(40).optional(),
  instrument: optionalTrimmed(60),
  location: optionalTrimmed(80),
  rating: z.coerce.number().int().min(1).max(5).optional(),
  title: optionalTrimmed(120),
  comment: z.string().trim().max(1200).optional(),
});

export const reviewVideoUploadRequestSchema = z.object({
  contentType: z.enum(ALLOWED_REVIEW_VIDEO_TYPES, {
    message: "Please upload an MP4, WebM, or MOV video file.",
  }),
  sizeBytes: z.coerce
    .number()
    .int()
    .min(1, "Video file appears empty.")
    .max(
      MAX_REVIEW_VIDEO_BYTES,
      "Video must be 50 MB or smaller."
    ),
});

export function videoExtensionForMime(mime: string): string {
  if (mime === "video/webm") return "webm";
  if (mime === "video/quicktime") return "mov";
  return "mp4";
}

const ALLOWED_ORIGINS = new Set(
  [
    "https://www.prosperworkmusic.com",
    "https://prosperworkmusic.com",
    "http://localhost:5173",
    "http://localhost:4173",
    "http://127.0.0.1:5173",
    "http://127.0.0.1:4173",
    process.env.WEBSITE_ORIGIN,
    process.env.NEXT_PUBLIC_WEBSITE_URL,
  ].filter((origin): origin is string => Boolean(origin))
);

export function buildPublicReviewsCorsHeaders(
  request: Request
): Record<string, string> {
  const origin = request.headers.get("origin");
  const allowOrigin =
    origin &&
    (ALLOWED_ORIGINS.has(origin) ||
      origin.endsWith(".prosperworkmusic.com") ||
      origin.endsWith(".vercel.app"))
      ? origin
      : "https://www.prosperworkmusic.com";

  return {
    "Access-Control-Allow-Origin": allowOrigin,
    "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
    "Access-Control-Allow-Headers": "Content-Type",
    "Access-Control-Max-Age": "86400",
    Vary: "Origin",
  };
}

export function computeReviewStats(
  ratings: Array<{ rating: number }>
): ReviewStats {
  const distribution: Record<1 | 2 | 3 | 4 | 5, number> = {
    1: 0,
    2: 0,
    3: 0,
    4: 0,
    5: 0,
  };
  let sum = 0;
  let count = 0;

  for (const row of ratings) {
    const r = Number(row.rating);
    if (r >= 1 && r <= 5) {
      const key = Math.round(r) as 1 | 2 | 3 | 4 | 5;
      distribution[key] += 1;
      sum += r;
      count += 1;
    }
  }

  return {
    averageRating: count > 0 ? Math.round((sum / count) * 10) / 10 : 0,
    totalCount: count,
    distribution,
  };
}
