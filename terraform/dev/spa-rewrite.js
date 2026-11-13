// CloudFront viewer-request 함수. frontend.tf에서 templatefile()로 API 도메인 값을 넣는다.
// 기본 behavior(화면)와 /product-images/*에 연결한다. /api/*와 /actuator/health는 이 함수를 거치지 않는다.
//   1. API 전용 주소로 들어온 요청은 404를 돌려준다(API 주소에서 화면·이미지를 내보내지 않는다).
//   2. 확장자가 없는 경로(React 라우트)는 index.html로 보낸다. 이미지 키는 확장자가 있어 그대로 간다.
// Terraform 템플릿으로 읽으므로 JS 템플릿 문자열(백틱과 달러 중괄호)과 퍼센트 중괄호를 쓰지 않는다.
var API_DOMAIN = '${api_domain}';

function handler(event) {
  var request = event.request;
  var host = request.headers.host ? request.headers.host.value.toLowerCase() : '';
  if (host === API_DOMAIN) {
    return { statusCode: 404, statusDescription: 'Not Found' };
  }

  var lastSegment = request.uri.split('/').pop();
  if (lastSegment.indexOf('.') === -1) {
    request.uri = '/index.html';
  }
  return request;
}
