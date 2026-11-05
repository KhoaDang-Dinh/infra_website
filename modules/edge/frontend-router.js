function handler(event) {
  var request = event.request;
  var uri = request.uri || '/';

  if (uri === '/') {
    request.uri = '/index.html';
    return request;
  }

  if (uri === '/app' || uri.indexOf('/app/') === 0) {
    var leaf = uri.substring(uri.lastIndexOf('/') + 1);
    if (uri === '/app' || leaf.indexOf('.') === -1) {
      request.uri = '/app.html';
    }
    return request;
  }

  var last = uri.substring(uri.lastIndexOf('/') + 1);
  if (uri.charAt(uri.length - 1) !== '/' && last.indexOf('.') === -1) {
    request.uri = uri + '.html';
  }

  return request;
}
