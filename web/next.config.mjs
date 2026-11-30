const isGHA = process.env.GITHUB_ACTIONS === "true";
const isCapacitorBuild = process.env.SAMA_BUILD_TARGET === "capacitor";
const repo = process.env.GITHUB_REPOSITORY ? process.env.GITHUB_REPOSITORY.split("/")[1] : "";
const isUserSite = repo.endsWith(".github.io");

// GitHub Pages needs a repository base path. Capacitor serves the exported
// application from its local WebView origin and must keep root-relative assets.
const basePath = isGHA && !isCapacitorBuild && repo && !isUserSite ? `/${repo}` : "";

/** @type {import('next').NextConfig} */
const nextConfig = {
  output: "export",
  trailingSlash: true,
  images: { unoptimized: true },
  env: {
    NEXT_PUBLIC_BASE_PATH: basePath,
  },
  ...(basePath ? { basePath, assetPrefix: basePath } : {}),
};

export default nextConfig;
