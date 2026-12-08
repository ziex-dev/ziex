/** @type {import('next').NextConfig} */
const nextConfig = {
  output: 'standalone',
  // No framework in the benchmark compresses responses
  compress: false,
};

export default nextConfig;
