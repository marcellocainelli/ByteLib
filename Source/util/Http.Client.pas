unit Http.Client;

{ Cliente HTTP único do projeto. Toda requisição passa por aqui e usa RestRequest4D
  (constituição C4). Não usa VCL; pode rodar dentro do worker. }

interface

uses
  System.SysUtils,
  System.Classes,
  System.Generics.Collections,
  RESTRequest4D;

type
  THttpResposta = record
    StatusCode: Integer;
    Conteudo: string;
    Cabecalhos: TArray<string>; // "Nome=Valor" de cada cabeçalho da resposta
    function Sucesso: Boolean;
    function Cabecalho(const ANome: string): string;
  end;

  EHttpErro = class(Exception)
  strict private
    FStatusCode: Integer;
    FConteudo: string;
  public
    constructor Create(const AMetodo, AUrl: string; AStatusCode: Integer; const AConteudo: string);
    property StatusCode: Integer read FStatusCode;
    property Conteudo: string read FConteudo;
  end;

  /// <summary>Procedimento usado para esperar (permite cancelar a espera quando o app fecha).</summary>
  TAguardarProc = reference to procedure(AMilissegundos: Integer);

  TCampoFormulario = TPair<string, string>;

  THttpClient = class
  strict private
    type
      TAutenticacao = (auNenhuma, auBearer, auBasica);
    var
      FAutenticacao: TAutenticacao;
      FToken: string;
      FUsuario: string;
      FSenha: string;
      FCabecalhos: TDictionary<string, string>;
      FUserAgent: string;
      FTimeoutMs: Integer;
      FMaxTentativas429: Integer;
      FEspera429Ms: Integer;
      FAguardar: TAguardarProc;
    function NovaRequisicao(const AUrl: string): IRequest;
    function Executar(const AMetodo, AUrl, ACorpo: string;
      const ACamposFormulario: TArray<TCampoFormulario>;
      const ACorpoBinario: TBytes = nil; const ATipoBinario: string = ''): THttpResposta;
  public
    constructor Create;
    destructor Destroy; override;

    procedure UsarBearer(const AToken: string);
    procedure UsarBasica(const AUsuario, ASenha: string);
    procedure SemAutenticacao;
    procedure AdicionarCabecalho(const ANome, AValor: string);
    procedure LimparCabecalhos;

    function Get(const AUrl: string): THttpResposta;
    function Post(const AUrl: string; const ACorpoJson: string = ''): THttpResposta;
    function Put(const AUrl: string; const ACorpoJson: string): THttpResposta;
    function Patch(const AUrl: string; const ACorpoJson: string): THttpResposta;
    function PostFormulario(const AUrl: string; const ACampos: TArray<TCampoFormulario>): THttpResposta;
    /// <summary>PUT com conteúdo binário (arquivos). Os cabeçalhos extras vêm de AdicionarCabecalho.</summary>
    function PutBinario(const AUrl: string; const AConteudo: TBytes; const AContentType: string): THttpResposta;
    /// <summary>DELETE sem corpo. Os cabeçalhos extras vêm de AdicionarCabecalho.</summary>
    function Delete(const AUrl: string): THttpResposta;

    /// <summary>Gera EHttpErro se o status não for 2xx. Devolve o conteúdo.</summary>
    class function ExigirSucesso(const AResposta: THttpResposta; const AMetodo, AUrl: string): string; static;

    class function Campo(const ANome, AValor: string): TCampoFormulario; static;

    property UserAgent: string read FUserAgent write FUserAgent;
    property TimeoutMs: Integer read FTimeoutMs write FTimeoutMs;
    property MaxTentativas429: Integer read FMaxTentativas429 write FMaxTentativas429;
    property Espera429Ms: Integer read FEspera429Ms write FEspera429Ms;
    property Aguardar: TAguardarProc read FAguardar write FAguardar;
  end;

implementation

uses
  REST.Types;

const
  HTTP_LIMITE_REQUISICOES = 429;

{ THttpResposta }

function THttpResposta.Sucesso: Boolean;
begin
  Result := (StatusCode >= 200) and (StatusCode <= 299);
end;

function THttpResposta.Cabecalho(const ANome: string): string;
var
  LLinha: string;
  LSeparador: Integer;
begin
  Result := '';
  for LLinha in Cabecalhos do
  begin
    LSeparador := Pos('=', LLinha);
    if (LSeparador > 0) and SameText(Trim(Copy(LLinha, 1, LSeparador - 1)), ANome) then
      Exit(Trim(Copy(LLinha, LSeparador + 1, MaxInt)));
  end;
end;

{ EHttpErro }

constructor EHttpErro.Create(const AMetodo, AUrl: string; AStatusCode: Integer; const AConteudo: string);
var
  LUrlSemToken: string;
begin
  FStatusCode := AStatusCode;
  FConteudo := AConteudo;
  // Não expõe tokens passados na URL (Tray) no log.
  LUrlSemToken := AUrl;
  if Pos('access_token=', LUrlSemToken) > 0 then
    LUrlSemToken := Copy(LUrlSemToken, 1, Pos('access_token=', LUrlSemToken) - 1) + 'access_token=***';
  inherited CreateFmt('HTTP %d em %s %s: %s', [AStatusCode, AMetodo, LUrlSemToken, Copy(AConteudo, 1, 1000)]);
end;

{ THttpClient }

constructor THttpClient.Create;
begin
  inherited;
  FCabecalhos := TDictionary<string, string>.Create;
  FAutenticacao := auNenhuma;
  FTimeoutMs := 60000;
  FMaxTentativas429 := 3;
  FEspera429Ms := 60000;
  FAguardar :=
    procedure(AMilissegundos: Integer)
    begin
      Sleep(AMilissegundos);
    end;
end;

destructor THttpClient.Destroy;
begin
  FCabecalhos.Free;
  inherited;
end;

class function THttpClient.Campo(const ANome, AValor: string): TCampoFormulario;
begin
  Result := TCampoFormulario.Create(ANome, AValor);
end;

procedure THttpClient.UsarBearer(const AToken: string);
begin
  FAutenticacao := auBearer;
  FToken := AToken;
end;

procedure THttpClient.UsarBasica(const AUsuario, ASenha: string);
begin
  FAutenticacao := auBasica;
  FUsuario := AUsuario;
  FSenha := ASenha;
end;

procedure THttpClient.SemAutenticacao;
begin
  FAutenticacao := auNenhuma;
end;

procedure THttpClient.AdicionarCabecalho(const ANome, AValor: string);
begin
  FCabecalhos.AddOrSetValue(ANome, AValor);
end;

procedure THttpClient.LimparCabecalhos;
begin
  FCabecalhos.Clear;
end;

function THttpClient.NovaRequisicao(const AUrl: string): IRequest;
var
  LCabecalho: TPair<string, string>;
begin
  Result := TRequest.New
    .BaseURL(AUrl)
    .Timeout(FTimeoutMs)
    .RaiseExceptionOn500(False)
    .Accept('application/json');

  if FUserAgent <> '' then
    Result.UserAgent(FUserAgent);

  case FAutenticacao of
    auBearer: Result.TokenBearer(FToken);
    auBasica: Result.BasicAuthentication(FUsuario, FSenha);
  end;

  for LCabecalho in FCabecalhos do
    Result.AddHeader(LCabecalho.Key, LCabecalho.Value, [TRESTRequestParameterOption.poDoNotEncode]);
end;

function THttpClient.Executar(const AMetodo, AUrl, ACorpo: string;
  const ACamposFormulario: TArray<TCampoFormulario>;
  const ACorpoBinario: TBytes; const ATipoBinario: string): THttpResposta;
var
  LTentativa: Integer;
  LRequisicao: IRequest;
  LResposta: IResponse;
  LCampo: TCampoFormulario;
begin
  LTentativa := 0;
  repeat
    Inc(LTentativa);
    LRequisicao := NovaRequisicao(AUrl);

    if Length(ACorpoBinario) > 0 then
    begin
      // AddBody assume a posse do stream e o libera.
      LRequisicao.AddBody(TBytesStream.Create(Copy(ACorpoBinario)), True);
      LRequisicao.ContentType(ATipoBinario);
    end
    else if Length(ACamposFormulario) > 0 then
    begin
      LRequisicao.ContentType('application/x-www-form-urlencoded');
      for LCampo in ACamposFormulario do
        LRequisicao.AddField(LCampo.Key, LCampo.Value);
    end
    else if ACorpo <> '' then
    begin
      LRequisicao.ContentType('application/json');
      LRequisicao.AddBody(ACorpo);
    end
    else
      LRequisicao.ContentType('application/json');

    try
      if AMetodo = 'GET' then
        LResposta := LRequisicao.Get
      else if AMetodo = 'POST' then
        LResposta := LRequisicao.Post
      else if AMetodo = 'PUT' then
        LResposta := LRequisicao.Put
      else if AMetodo = 'PATCH' then
        LResposta := LRequisicao.Patch
      else if AMetodo = 'DELETE' then
        LResposta := LRequisicao.Delete
      else
        raise Exception.Create('Método HTTP não suportado: ' + AMetodo);
    except
      on E: EHttpErro do
        raise;
      on E: Exception do
        // Falha de rede/SSL: não houve resposta HTTP.
        raise EHttpErro.Create(AMetodo, AUrl, 0, E.ClassName + ' - ' + E.Message);
    end;

    Result.StatusCode := LResposta.StatusCode;
    Result.Conteudo := LResposta.Content;
    Result.Cabecalhos := LResposta.Headers.ToStringArray;

    // C4.3 - limite de requisições: espera e tenta de novo.
    if (Result.StatusCode = HTTP_LIMITE_REQUISICOES) and (LTentativa < FMaxTentativas429) then
      FAguardar(FEspera429Ms)
    else
      Break;
  until False;
end;

function THttpClient.Get(const AUrl: string): THttpResposta;
begin
  Result := Executar('GET', AUrl, '', nil);
end;

function THttpClient.Post(const AUrl, ACorpoJson: string): THttpResposta;
begin
  Result := Executar('POST', AUrl, ACorpoJson, nil);
end;

function THttpClient.Put(const AUrl, ACorpoJson: string): THttpResposta;
begin
  Result := Executar('PUT', AUrl, ACorpoJson, nil);
end;

function THttpClient.Patch(const AUrl, ACorpoJson: string): THttpResposta;
begin
  Result := Executar('PATCH', AUrl, ACorpoJson, nil);
end;

function THttpClient.PostFormulario(const AUrl: string; const ACampos: TArray<TCampoFormulario>): THttpResposta;
begin
  Result := Executar('POST', AUrl, '', ACampos);
end;

function THttpClient.PutBinario(const AUrl: string; const AConteudo: TBytes; const AContentType: string): THttpResposta;
begin
  Result := Executar('PUT', AUrl, '', nil, AConteudo, AContentType);
end;

function THttpClient.Delete(const AUrl: string): THttpResposta;
begin
  Result := Executar('DELETE', AUrl, '', nil);
end;

class function THttpClient.ExigirSucesso(const AResposta: THttpResposta; const AMetodo, AUrl: string): string;
begin
  if not AResposta.Sucesso then
    raise EHttpErro.Create(AMetodo, AUrl, AResposta.StatusCode, AResposta.Conteudo);
  Result := AResposta.Conteudo;
end;

end.
