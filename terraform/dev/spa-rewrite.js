// CloudFront viewer-request 함수. 확장자가 없는 경로(React 라우트)는 index.html로 보낸다.
// /api/*와 /actuator/health는 다른 behavior라서 이 함수를 거치지 않는다.
function handler(event) {
  var request = event.request;
  var lastSegment = request.uri.split('/').pop();
  if (lastSegment.indexOf('.') === -1) {
    request.uri = '/index.html';
  }
  return request;
}
