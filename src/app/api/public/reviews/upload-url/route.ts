import { randomUUID } from "node:crypto";
import { NextResponse } from "next/server";
import { provisioningClient } from "@/lib/supabase/server";
import {
  REVIEW_VIDEO_BUCKET,
  buildPublicReviewsCorsHeaders,
  reviewVideoUploadRequestSchema,
  videoExtensionForMime,
} from "@/lib/academy/reviews";

export const dynamic = "force-dynamic";

const RATE_WINDOW_MS = 15 * 60 * 1000;
const RATE_MAX_UPLOADS = 5;
const uploadBuckets = new Map<string, number[]>();

function isRateLimited(ip: string): boolean {
  const now = Date.now();
  const timestamps = (uploadBuckets.get(ip) || []).filter(
    (t) => now - t < RATE_WINDOW_MS
  );
  if (timestamps.length >= RATE_MAX_UPLOADS) {
    uploadBuckets.set(ip, timestamps);
    return true;
  }
  timestamps.push(now);
  uploadBuckets.set(ip, timestamps);
  if (uploadBuckets.size > 2000) {
    for (const [key, list] of uploadBuckets.entries()) {
      const fresh = list.filter((t) => now - t < RATE_WINDOW_MS);
      if (fresh.length === 0) uploadBuckets.delete(key);
      else uploadBuckets.set(key, fresh);
    }
  }
  return false;
}

export async function OPTIONS(request: Request) {
  return new NextResponse(null, {
    status: 204,
    headers: buildPublicReviewsCorsHeaders(request),
  });
}

export async function POST(request: Request) {
  const headers = {
    ...buildPublicReviewsCorsHeaders(request),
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
            "Too many video uploads from this network. Please try again in a few minutes.",
        },
        { status: 429, headers }
      );
    }

    const rawBody = await request.json().catch(() => null);
    const parsed = reviewVideoUploadRequestSchema.safeParse(rawBody);
    if (!parsed.success) {
      return NextResponse.json(
        {
          error:
            parsed.error.issues[0]?.message ||
            "Please select a valid MP4, WebM, or MOV video (max 50 MB).",
        },
        { status: 400, headers }
      );
    }

    const { contentType } = parsed.data;
    const now = new Date();
    const ym = `${now.getUTCFullYear()}-${String(
      now.getUTCMonth() + 1
    ).padStart(2, "0")}`;
    const ext = videoExtensionForMime(contentType);
    const path = `reviews/${ym}/${randomUUID()}.${ext}`;

    const admin = provisioningClient();
    const { data, error } = await admin.storage
      .from(REVIEW_VIDEO_BUCKET)
      .createSignedUploadUrl(path);

    if (error || !data?.signedUrl) {
      console.error("Failed to create signed video upload URL:", error);
      return NextResponse.json(
        { error: "Video upload is temporarily unavailable." },
        { status: 500, headers }
      );
    }

    return NextResponse.json(
      {
        path,
        signedUrl: data.signedUrl,
        token: data.token,
        contentType,
      },
      { status: 200, headers }
    );
  } catch (err) {
    console.error("POST /api/public/reviews/upload-url error:", err);
    return NextResponse.json(
      { error: "Video upload is temporarily unavailable." },
      { status: 500, headers }
    );
  }
}
