### 模块化

- 裸写 \<script\> 会将脚本对象挂到全局的window对象下，会污染环境
- 裸写会存在 依赖问题，默认按script标签从上到下顺序导入，如果脚本之间存在依赖，顺序错了就会导致脚本运行失败
- 模块化后，显式的export import就能：不污染环境、不产生顺序依赖问题


### vite与前端构建

- 解耦式的开发方式产生了一个问题：文件太多了，导致大量的request，托慢加载速度
- naive的开发流程存在一个问题：现代浏览器具有缓存机制，通过文件名判断是否已经request了对应文件，有就用存的而不进行request。此时若更改了一个文件的内容但名字没变，更改就无法在客户端被更新
- 模块化导致了一个问题：模块化脚本无法通过“本地文件”的方式打开（出于某些安全原因），所以你得有个服务器，但如果是远端服务器，那就得commit -> push -> pull -> refresh的来会跑，很麻烦

上述的问题是典型的“工程治理【安全规范】-开发体验【顺手高效】-用户体验【高效轻量】”的权衡问题，而构建工具就是来解决它的

- 本地服务器、热更新——部署测试问题
- 文件合并——解耦导致文件太多太碎问题
- 文件名指纹——缓存问题

vite就是最常用的前端构建工具，它是js编写的，需要一个js解释器来运行，这里就请出node.js
- dist：构建出来的用于发布时的资源，包含合并后的各种文件（assets子目录）和index.html
  - 显然，你无法合并一个在运行时才从网络上下载的脚本，所以极致的优化需要你下载包到本地
- vite.config.js：一些设置，尤其是插件——比如react框架的翻译插件。默认是没有的，需要时再创建


### npm

- package.json：主要包含 项目名、版本号、依赖、脚本
  - 依赖：有两种
    - 开发依赖devDeps：比如vite，安装时要带 -D 标志。它在构建时不会被放到dist里
    - 运行依赖deps
  - 脚本：方便开发用的，可以通过npm run xxx来执行，避免输入完整的脚本名导致的麻烦。它会先在node_modules/.bin里找xxx对应的命令，找不到再按shell的方式找
- package-lock.json：记录依赖的精确版本，一般要git


### 前端框架React/Vue

- 两者都是管理 UI 组件 —— 样式和代码一体包装
- React的全球下载量高
- React --编写--> 组件 --vite翻译--> html/css/js，这需要vite认识React，所以存在一个插件 @vitejs/plugin-react

React的基本目录结构：
- src
  - components：组件代码，一般是jsx后缀，是react对js的扩展格式
  - css：样式定义
  - App.jsx：最外层的大组件，描述了一整个app的逻辑和结构
  - main.jsx：挂载脚本，把App组件挂载到某个html元素上
- index.html：提供一个挂载节点（通常是\<div\>）给main.jsx


### 数据驱动界面

- 一种设计思想——由数据来决定界面内容
- 三种数据来源：硬编码、url、前后端
  - 硬编码：在src下建一个data子目录，里面放js文件来保存数据
  - url：在src下建一个router子目录，里面放js文件来保存路由
  - 前后端：通过前后端代码对用户操作进行反应


### React之上的生产级框架Next.js

- 处理路由、SEO、首屏渲染等
- 路由：最simple的vite项目只有一个index.html，此时若想直接通过url访问其他页面，比如 /xxx，会404，因为找不到这个文件
- SEO：通常爬虫不执行JS，拿到的是空页面，所以需要在服务端渲染，把html返回给爬虫
- 首屏渲染：最simple的vite项目的index.html是空的，需要继续下载里面的js然后运行才有内容，这很慢

Next.js的实现方式：
- 路由：约定目录结构，一个基本的nextjs结构如下：
  - app：路由目录，每个子目录都是一个路由，本身是根路由，每个路由下有一个page.jsx文件，意义类似于react的App.jsx，但一般会更单纯；还有一个可选的layout.jsx文件，用于定义页面布局，根页面的layout.jsx是必须的，它的作用类似index.html + main.jsx + App.jsx
  - components、css、data：这几个就是从原来的src里拆出来的，components的语法有些不一样
    - components里比react多的一个重要的语句是顶层的“use client”，有这个语句的组件需要动态渲染，所以得客户端运行js代码，没有的则是静态的，可以服务端预渲染（当然，有use client的组件也有可以预渲染的部分，nextjs也会做）

**使用nextjs后，原来的vite就换成next了，包括构建命令和配置文件next.config.mjs**

nextjs项目的部署：
- 基于nextjs提供的服务进程：通过这个服务进程来动态渲染，nextjs的默认配置
- 静态编译 + 后端动态：本项目用这个，需要在next.config.mjs里配置const nextConfig = {output: "export",};
  - 输出目录由dist变为out
