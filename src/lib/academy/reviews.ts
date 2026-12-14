import { z } from "zod";

export type ReviewStatus = "pending" | "approved" | "rejected";
export type ReviewSource = "website" | "portal" | "admin";

export interface WebsiteReviewRecord {
  id: string;
  reviewer_name: string;
  reviewer_role: string;
  instrument: string | null;
  location: string | null;
  rating: number;
  title: string | null;
  comment: string;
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

export const publicReviewSubmitSchema = z.object({
  reviewer_name: z
    .string()
    .trim()
    .min(2, "Please enter your name (at least 2 characters).")
    .max(80, "Name must be 80 characters or fewer."),
  reviewer_role: z
    .string()
    .trim()
    .min(2)
    .max(40)
    .default("Parent"),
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
    .min(10, "Please share at least 10 characters in your review.")
    .max(1200, "Review must be 1,200 characters or fewer."),
  website_hp: z.string().optional(),
});

export const adminCreateReviewSchema = publicReviewSubmitSchema
  .omit({ website_hp: true })
  .extend({
    status: z.enum(["pending", "approved", "rejected"]).default("approved"),
    is_featured: z.boolean().default(false),
    is_verified: z.boolean().default(true),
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
  comment: z.string().trim().min(10).max(1200).optional(),
});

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
