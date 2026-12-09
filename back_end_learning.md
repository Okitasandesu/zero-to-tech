### http协议

- 请求/响应格式：
  - 请求行：请求方法 路径 HTTP版本
  - 响应行：状态码 状态描述，典型特征是：2xx 成功，4xx 客户端错误，5xx 服务端错误
  - 请求头：比较重要的是User-Agent、Cookie、Authorization（一般是放api token用的），在POST等需要请求体的方法中，需要包含Content-Type等
  - 响应头：比较重要的是Content-Type，包含响应体的类型（html、json、text等）以及字符集等
  - 请求/响应体
- 请求方法：GET、POST、PUT、DELETE、OPTIONS、HEAD、PATCH等（RESTful API）
  - OPTIONS：用于获取资源的请求方法，不实际修改资源状态
  - PUT、PATCH：用于更新资源，PUT会完全替换资源，PATCH会部分更新资源
  - DELETE：用于删除资源


### FastAPI框架

- 标准组件：
  - FastAPI应用：FastAPI应用是FastAPI框架的核心，它定义了路由、视图函数、依赖项等。
    - 路由：路由是FastAPI应用的入口，它将请求映射到视图函数。
    - 视图函数：视图函数是FastAPI应用的处理函数，它接收请求并返回响应。
    - 依赖项：依赖项是FastAPI应用的依赖，它用于注入请求参数、数据库连接等。
  - uvicorn服务器：用于运行FastAPI应用的服务器，它支持异步IO和多线程。
  - Pydantic数据模型：用于定义FastAPI应用的请求和响应数据模型，它最重要的作用是**数据验证（类型、范围、是否可选等）**。（严格来说这东西和FastAPI无绑定关系，Pydantic是一个独立的库）
- 典型代码结构：
  - 

### 前后端联调与CORS

- debug顺序：浏览器F12 network（看请求是否发出，即network里有没有出现对应的请求项）-> 后端日志（看是否有接收到对应的请求）-> 浏览器F12 console（看是否有报错信息）
- CORS：跨源资源共享，即浏览器不允许网页的JS脚本读取没有得到授权的跨源响应（源：协议+域名+端口）
  - 解决：原理上，是在响应头里加上“Access-Control-Allow-Origin”字段，值为允许的源（*表示所有源）; FastAPI通过中间件实现统一的CORS处理
    - 中间件：每个请求和响应都会经过的代码
- OPTIONS请求：用于获取资源的请求方法，不实际修改资源状态，用于预检请求（preflight，浏览器会自动发送）
  - 为什么会有它？对于非简单请求（如POST、PUT等可能会改变资源的方法），浏览器需要确保能够发送这种请求，避免因为CORS问题导致请求失败，但后端已经按请求修改了资源的情况
  - 处理：原理上，是在响应头里加上“Access-Control-Allow-Methods”字段，值为允许的请求方法（如GET、POST、PUT等）；FastAPI依旧是通过中间件实现统一处理（OPTIONS是CORS的一部分，所以配置也是在CORS中间件里）
- 作为配置的地址：前端向后端请求时，地址应当作为配置项，运行时加载，而非硬编码
  - nextjs的配置文件叫 .env.local，格式是key=val；使用时通过process.env.key获取
  - 值得注意的是：配置文件通常要被.gitignore
