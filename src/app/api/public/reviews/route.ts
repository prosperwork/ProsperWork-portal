import { NextResponse } from "next/server";
import { provisioningClient } from "@/lib/supabase/server";
import {
  computeReviewStats,
  publicReviewSubmitSchema,
  type PublicWebsiteReview,
} from "@/lib/academy/reviews";

export const dynamic = "force-dynamic";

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

function corsHeaders(request: Request): Record<string, string> {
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

// Simple per-IP in-memory rate limit: max 5 review submissions per 15 minutes
const RATE_WINDOW_MS = 15 * 60 * 1000;
const RATE_MAX_REQUESTS = 5;
const submissionBuckets = new Map<string, number[]>();

function isRateLimited(ip: string): boolean {
  const now = Date.now();
  const timestamps = (submissionBuckets.get(ip) || []).filter(
    (t) => now - t < RATE_WINDOW_MS
  );
  if (timestamps.length >= RATE_MAX_REQUESTS) {
    submissionBuckets.set(ip, timestamps);
    return true;
  }
  timestamps.push(now);
  submissionBuckets.set(ip, timestamps);
  if (submissionBuckets.size > 2000) {
    for (const [key, list] of submissionBuckets.entries()) {
      const fresh = list.filter((t) => now - t < RATE_WINDOW_MS);
      if (fresh.length === 0) submissionBuckets.delete(key);
      else submissionBuckets.set(key, fresh);
    }
  }
  return false;
}

export async function OPTIONS(request: Request) {
  return new NextResponse(null, {
    status: 204,
    headers: corsHeaders(request),
  });
}

export async function GET(request: Request) {
  const headers = {
    ...corsHeaders(request),
    "Cache-Control": "public, s-maxage=60, stale-while-revalidate=300",
  };

  try {
    const { searchParams } = new URL(request.url);
    const featuredOnly = searchParams.get("featured") === "true";
    const limitParam = Number(searchParams.get("limit"));
    const limit =
      Number.isFinite(limitParam) && limitParam > 0
        ? Math.min(Math.floor(limitParam), 100)
        : 50;

    const admin = provisioningClient();

    const [statsRes, reviewsRes] = await Promise.all([
      admin
        .from("pw_website_reviews")
        .select("rating")
        .eq("status", "approved"),
      (() => {
        let query = admin
          .from("pw_website_reviews")
          .select(
            "id,reviewer_name,reviewer_role,instrument,location,rating,title,comment,is_featured,is_verified,created_at"
          )
          .eq("status", "approved")
          .order("is_featured", { ascending: false })
          .order("created_at", { ascending: false })
          .limit(limit);
        if (featuredOnly) {
          query = query.eq("is_featured", true);
        }
        return query;
      })(),
    ]);

    if (statsRes.error || reviewsRes.error) {
      console.error(
        "Failed to fetch public reviews:",
        statsRes.error || reviewsRes.error
      );
      return NextResponse.json(
        { error: "Reviews are temporarily unavailable." },
        { status: 500, headers }
      );
    }

    const stats = computeReviewStats(statsRes.data || []);
    const reviews = (reviewsRes.data || []) as PublicWebsiteReview[];

    return NextResponse.json({ reviews, stats }, { status: 200, headers });
  } catch (err) {
    console.error("GET /api/public/reviews error:", err);
    return NextResponse.json(
      { error: "Reviews are temporarily unavailable." },
      { status: 500, headers }
    );
  }
}

export async function POST(request: Request) {
  const headers = {
    ...corsHeaders(request),
    "Cache-Control": "no-store",
  };

  try {
    const forwardedFor = request.headers.get("x-forwarded-for");
    const ip =
      forwardedFor?.split(",")[0]?.trim() ||
      request.headers.get("x-real-ip") ||
      "unknown";

    if (isRateLimited(ip)) {
      return NextResponse.json(
        {
          error:
            "Too many review submissions from this network. Please try again in a few minutes.",
        },
        { status: 429, headers }
      );
    }

    const rawBody = await request.json().catch(() => null);
    if (!rawBody || typeof rawBody !== "object") {
      return NextResponse.json(
        { error: "Invalid request payload." },
        { status: 400, headers }
      );
    }

    const parsed = publicReviewSubmitSchema.safeParse(rawBody);
    if (!parsed.success) {
      const firstIssue =
        parsed.error.issues[0]?.message ||
        "Please check your review details and try again.";
      return NextResponse.json(
        { error: firstIssue },
        { status: 400, headers }
      );
    }

    const { website_hp, ...reviewData } = parsed.data;

    // Honeypot triggered — pretend success without saving
    if (website_hp && website_hp.trim().length > 0) {
      return NextResponse.json(
        {
          ok: true,
          message:
            "Thank you! Your review has been submitted and will appear once approved by our team.",
        },
        { status: 201, headers }
      );
    }

    const admin = provisioningClient();
    const { error } = await admin.from("pw_website_reviews").insert({
      reviewer_name: reviewData.reviewer_name,
      reviewer_role: reviewData.reviewer_role,
      instrument: reviewData.instrument,
      location: reviewData.location,
      rating: reviewData.rating,
      title: reviewData.title,
      comment: reviewData.comment,
      status: "pending",
      is_featured: false,
      is_verified: false,
      source: "website",
    });

    if (error) {
      console.error("Failed to insert website review:", error);
      return NextResponse.json(
        { error: "Could not submit your review right now. Please try again." },
        { status: 500, headers }
      );
    }

    return NextResponse.json(
      {
        ok: true,
        message:
          "Thank you! Your review has been submitted and will appear on the website once approved by our team.",
      },
      { status: 201, headers }
    );
  } catch (err) {
    console.error("POST /api/public/reviews error:", err);
    return NextResponse.json(
      { error: "Could not submit your review right now. Please try again." },
      { status: 500, headers }
    );
  }
}
