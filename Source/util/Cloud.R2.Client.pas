unit Cloud.R2.Client;

{ Envio de arquivos para o Cloudflare R2 (API compatível com S3, assinatura AWS Signature V4).
  Baseado no Prj_R2Cloudfare, reduzido ao upload e com o HTTP pelo THttpClient (RestRequest4D).
  Regras em specs/features/fotos-r2.md - seção "Protocolo R2".

  Unit compartilhada: não sabe onde a configuração é guardada nem como é criptografada.
  Quem usa carrega TConfiguracaoR2 (no ByteEcommerce: Repository.ConfigR2) e passa os dados abertos. }

interface

uses
  System.SysUtils,
  Http.Client;

type
  /// <summary>Acesso ao bucket R2, com as credenciais já abertas.</summary>
  TConfiguracaoR2 = record
    Habilitado: Boolean;
    AccountId: string;
    AccessKeyId: string;
    SecretAccessKey: string;
    Bucket: string;
    /// <summary>Endereço público do bucket (r2.dev ou domínio próprio).</summary>
    UrlPublica: string;

    /// <summary>True quando todos os campos de acesso estão preenchidos.</summary>
    function Completa: Boolean;
  end;

  TR2Client = class
  strict private
    const
      REGIAO = 'auto';
      SERVICO = 's3';
      ALGORITMO = 'AWS4-HMAC-SHA256';
      CABECALHOS_ASSINADOS = 'host;x-amz-content-sha256;x-amz-date';
      // Acima disso consideramos o relógio do Windows errado (o R2 tolera 15 minutos).
      TOLERANCIA_RELOGIO_MINUTOS = 5;
    class var
      // Diferença (servidor - Windows) aprendida numa resposta "relógio errado".
      FAjusteRelogio: TDateTime;
    var
      FConfiguracao: TConfiguracaoR2;
      FHttp: THttpClient;
    function Host: string;
    function CaminhoDoObjeto(const AChave: string): string;
    function AgoraUtc: TDateTime;
    function ChaveDeAssinatura(const ADataCurta: string): TBytes;
    function EnviarAssinado(const AChave: string; const AConteudo: TBytes; const AContentType: string): THttpResposta;
    function AjustouRelogio(const AResposta: THttpResposta): Boolean;
  public
    constructor Create(const AConfiguracao: TConfiguracaoR2; AAguardar: TAguardarProc);
    destructor Destroy; override;

    /// <summary>Grava (ou substitui) o objeto AChave no bucket. Gera EHttpErro se o R2 recusar.</summary>
    procedure Enviar(const AChave: string; const AConteudo: TBytes; const AContentType: string);
    /// <summary>Link público do objeto (Url_Publica + chave).</summary>
    function UrlPublica(const AChave: string): string;
  end;

implementation

uses
  System.Hash,
  System.DateUtils,
  System.StrUtils;

{ TConfiguracaoR2 }

function TConfiguracaoR2.Completa: Boolean;
begin
  Result := (Trim(AccountId) <> '') and (Trim(AccessKeyId) <> '') and (Trim(SecretAccessKey) <> '') and
    (Trim(Bucket) <> '') and (Trim(UrlPublica) <> '');
end;

function Hex(const ABytes: TBytes): string;
const
  DIGITOS: array[0..15] of Char = '0123456789abcdef';
var
  LIndice: Integer;
begin
  SetLength(Result, Length(ABytes) * 2);
  for LIndice := 0 to High(ABytes) do
  begin
    Result[LIndice * 2 + 1] := DIGITOS[ABytes[LIndice] shr 4];
    Result[LIndice * 2 + 2] := DIGITOS[ABytes[LIndice] and $0F];
  end;
end;

function Sha256Hex(const ABytes: TBytes): string;
var
  LHash: THashSHA2;
begin
  LHash := THashSHA2.Create(THashSHA2.TSHA2Version.SHA256);
  LHash.Update(ABytes);
  Result := Hex(LHash.HashAsBytes);
end;

function Hmac(const AChave: TBytes; const ATexto: string): TBytes;
begin
  Result := THashSHA2.GetHMACAsBytes(TEncoding.UTF8.GetBytes(ATexto), AChave, THashSHA2.TSHA2Version.SHA256);
end;

/// <summary>Codifica um trecho do caminho conforme RFC 3986 (exigido pela assinatura V4).</summary>
function CodificarSegmento(const ATexto: string): string;
const
  NAO_RESERVADOS = ['A'..'Z', 'a'..'z', '0'..'9', '-', '.', '_', '~'];
var
  LByte: Byte;
begin
  Result := '';
  for LByte in TEncoding.UTF8.GetBytes(ATexto) do
    if AnsiChar(LByte) in NAO_RESERVADOS then
      Result := Result + Char(LByte)
    else
      Result := Result + '%' + IntToHex(LByte, 2);
end;

/// <summary>Lê o cabeçalho HTTP "Date" (RFC 1123, ex.: "Thu, 03 Dec 2026 14:05:09 GMT").</summary>
function TentarLerDataHttp(const ATexto: string; out AData: TDateTime): Boolean;
const
  MESES: array[1..12] of string = ('Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec');
var
  LPartes, LHora: TArray<string>;
  LMes: Integer;
begin
  Result := False;
  LPartes := Trim(ATexto).Split([' '], TStringSplitOptions.ExcludeEmpty);
  if Length(LPartes) < 5 then
    Exit;
  LMes := IndexText(LPartes[2], MESES) + 1;
  LHora := LPartes[4].Split([':']);
  if (LMes = 0) or (Length(LHora) <> 3) then
    Exit;
  Result := TryEncodeDateTime(StrToIntDef(LPartes[3], 0), LMes, StrToIntDef(LPartes[1], 0),
    StrToIntDef(LHora[0], -1), StrToIntDef(LHora[1], -1), StrToIntDef(LHora[2], -1), 0, AData);
end;

{ TR2Client }

constructor TR2Client.Create(const AConfiguracao: TConfiguracaoR2; AAguardar: TAguardarProc);
begin
  inherited Create;
  FConfiguracao := AConfiguracao;
  FHttp := THttpClient.Create;
  FHttp.TimeoutMs := 120000;
  if Assigned(AAguardar) then
    FHttp.Aguardar := AAguardar;
end;

destructor TR2Client.Destroy;
begin
  FHttp.Free;
  inherited;
end;

function TR2Client.Host: string;
begin
  Result := FConfiguracao.AccountId + '.r2.cloudflarestorage.com';
end;

function TR2Client.CaminhoDoObjeto(const AChave: string): string;
var
  LSegmento: string;
begin
  // Path-style: /{bucket}/{chave}, cada segmento codificado separadamente.
  Result := '/' + CodificarSegmento(FConfiguracao.Bucket);
  for LSegmento in AChave.Split(['/']) do
    Result := Result + '/' + CodificarSegmento(LSegmento);
end;

function TR2Client.AgoraUtc: TDateTime;
begin
  Result := TTimeZone.Local.ToUniversalTime(Now) + FAjusteRelogio;
end;

function TR2Client.ChaveDeAssinatura(const ADataCurta: string): TBytes;
begin
  Result := Hmac(TEncoding.UTF8.GetBytes('AWS4' + FConfiguracao.SecretAccessKey), ADataCurta);
  Result := Hmac(Result, REGIAO);
  Result := Hmac(Result, SERVICO);
  Result := Hmac(Result, 'aws4_request');
end;

function TR2Client.EnviarAssinado(const AChave: string; const AConteudo: TBytes;
  const AContentType: string): THttpResposta;
var
  LAgora: TDateTime;
  LDataHora, LDataCurta, LEscopo, LHashConteudo, LCaminho: string;
  LRequisicaoCanonica, LTextoParaAssinar, LAssinatura: string;
begin
  LAgora := AgoraUtc;
  LDataHora := FormatDateTime('yyyymmdd"T"hhnnss"Z"', LAgora);
  LDataCurta := FormatDateTime('yyyymmdd', LAgora);
  LEscopo := LDataCurta + '/' + REGIAO + '/' + SERVICO + '/aws4_request';
  LHashConteudo := Sha256Hex(AConteudo);
  LCaminho := CaminhoDoObjeto(AChave);

  LRequisicaoCanonica :=
    'PUT' + #10 +
    LCaminho + #10 +
    '' + #10 +                                 // sem query string
    'host:' + Host + #10 +
    'x-amz-content-sha256:' + LHashConteudo + #10 +
    'x-amz-date:' + LDataHora + #10 +
    #10 +
    CABECALHOS_ASSINADOS + #10 +
    LHashConteudo;

  LTextoParaAssinar :=
    ALGORITMO + #10 +
    LDataHora + #10 +
    LEscopo + #10 +
    Sha256Hex(TEncoding.UTF8.GetBytes(LRequisicaoCanonica));

  LAssinatura := Hex(Hmac(ChaveDeAssinatura(LDataCurta), LTextoParaAssinar));

  FHttp.LimparCabecalhos;
  FHttp.AdicionarCabecalho('x-amz-date', LDataHora);
  FHttp.AdicionarCabecalho('x-amz-content-sha256', LHashConteudo);
  FHttp.AdicionarCabecalho('Authorization', ALGORITMO +
    ' Credential=' + FConfiguracao.AccessKeyId + '/' + LEscopo +
    ', SignedHeaders=' + CABECALHOS_ASSINADOS +
    ', Signature=' + LAssinatura);

  Result := FHttp.PutBinario('https://' + Host + LCaminho, AConteudo, AContentType);
end;

function TR2Client.AjustouRelogio(const AResposta: THttpResposta): Boolean;
var
  LHoraServidor, LHoraLocal: TDateTime;
begin
  // Assinatura recusada por relógio errado: aprende a diferença pelo cabeçalho Date do R2.
  Result := False;
  if AResposta.StatusCode <> 403 then
    Exit;
  if not TentarLerDataHttp(AResposta.Cabecalho('Date'), LHoraServidor) then
    Exit;
  LHoraLocal := TTimeZone.Local.ToUniversalTime(Now);
  if Abs(MinutesBetween(LHoraServidor, LHoraLocal + FAjusteRelogio)) < TOLERANCIA_RELOGIO_MINUTOS then
    Exit;
  FAjusteRelogio := LHoraServidor - LHoraLocal;
  Result := True;
end;

procedure TR2Client.Enviar(const AChave: string; const AConteudo: TBytes; const AContentType: string);
var
  LResposta: THttpResposta;
begin
  LResposta := EnviarAssinado(AChave, AConteudo, AContentType);
  if AjustouRelogio(LResposta) then
    LResposta := EnviarAssinado(AChave, AConteudo, AContentType);
  THttpClient.ExigirSucesso(LResposta, 'PUT', 'R2 ' + FConfiguracao.Bucket + '/' + AChave);
end;

function TR2Client.UrlPublica(const AChave: string): string;
var
  LBase: string;
begin
  LBase := FConfiguracao.UrlPublica;
  while LBase.EndsWith('/') do
    LBase := LBase.Remove(LBase.Length - 1);
  Result := LBase + '/' + AChave;
end;

end.
