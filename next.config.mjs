/** @type {import('next').NextConfig} */
const nextConfig = {
  // 构建时把每个路由导出为静态 HTML/CSS/JS，产物位于 out/。
  // 这样 nginx 可以直接服务，无需常驻 Node.js 生产服务。
  output: "export",

  // 导出 text-lab/index.html，而不是 text-lab.html。
  // 这样 /text-lab 和 /text-lab/ 都能由 nginx 的 index 机制正确处理。
  trailingSlash: true,
};

export default nextConfig;
